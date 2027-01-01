import Foundation
import Testing
@testable import JetsamGuardCore
@testable import JetsamGuardAdapters

@Suite("MetricKit & Pre-Crash Snapshot Adapter Tests")
struct MetricKitCrashSnapshotTests {
    private let mib: UInt64 = 1024 * 1024
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTempSnapshotURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("JetsamGuardTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("last_survivability_snapshot.json", isDirectory: false)
    }

    @Test("CrashSnapshotStore saves, loads, and clears PreCrashSurvivabilitySnapshot atomically")
    func storeSavesLoadsAndClearsSnapshot() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = CrashSnapshotStore(fileURL: fileURL)
        #expect(try await store.load() == nil)

        let snapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: fixedDate,
            pressureLevel: .critical,
            thermalLevel: .serious,
            isInBackground: false,
            residentModelIDs: ["qwen2.5-1.5b-4bit"],
            totalResidentModelBytes: 950 * mib,
            activeInferenceCount: 1,
            availableHeadroomBytes: 240 * mib,
            memoryFootprintBytes: 2_760 * mib,
            processMemoryLimitBytes: 3 * gib,
            lastEventSummary: "pressure elevated -> critical (headroom=240.0 MiB, 8%)"
        )

        try await store.save(snapshot)
        let loaded = try await store.load()
        #expect(loaded == snapshot)

        try await store.clear()
        #expect(try await store.load() == nil)
    }

    @Test("CrashSnapshotStore captures live ResourceWatchdog state and persists high-signal events")
    func storeCapturesWatchdogStateAndAttachesToEvents() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 6 * gib)
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                timestamp: fixedDate,
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 2_400 * mib,
                memoryFootprintBytes: 600 * mib,
                processMemoryLimitBytes: 3 * gib,
                osPressureSignal: .normal,
                thermalLevel: .nominal,
                isInBackground: false
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        let store = CrashSnapshotStore(fileURL: fileURL)

        let attachTask = store.attach(to: watchdog)
        defer { attachTask.cancel() }

        let handle = FakeManagedModel(modelID: "gemma-3-1b-4bit", estimatedMemoryBytes: 900 * mib)
        try await watchdog.withModelLease(handle, at: fixedDate) {
            await watchdog.handleMemoryWarning(at: fixedDate.addingTimeInterval(1))
        }

        // Allow async event task to flush the persisted snapshot to disk.
        try await Task.sleep(nanoseconds: 50_000_000)

        let persisted = try await store.load()
        #expect(persisted != nil)
        #expect(persisted?.pressureLevel == .critical)
        #expect(persisted?.lastEventSummary != nil)
    }

    @Test("MetricKitSurvivabilitySubscriber correlates diagnostic reports with last persisted snapshot")
    func subscriberCorrelatesReportWithPersistedSnapshot() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = CrashSnapshotStore(fileURL: fileURL)
        let savedSnapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: fixedDate,
            pressureLevel: .emergency,
            thermalLevel: .fair,
            isInBackground: false,
            residentModelIDs: ["llama-3.2-1b-4bit"],
            totalResidentModelBytes: 1_100 * mib,
            activeInferenceCount: 1,
            availableHeadroomBytes: 120 * mib,
            memoryFootprintBytes: 2_880 * mib,
            processMemoryLimitBytes: 3 * gib,
            lastEventSummary: "leaseStopRequested id=llama-3.2-1b-4bit"
        )
        try await store.save(savedSnapshot)

        actor ReportBox {
            var reports: [MetricKitDiagnosticReport] = []
            func append(_ report: MetricKitDiagnosticReport) { reports.append(report) }
        }
        let box = ReportBox()

        let subscriber = MetricKitSurvivabilitySubscriber(store: store) { report in
            await box.append(report)
        }

        let delivered = await subscriber.deliverCorrelatedReport(
            payloadBeginDate: fixedDate.addingTimeInterval(-3600),
            payloadEndDate: fixedDate,
            peakMemoryUsageBytes: 2_950 * mib,
            averageSuspendedMemoryBytes: 180 * mib,
            crashDiagnosticCount: 1,
            crashSignalDescriptions: ["signal=9 reason=jetsam_memory_limit"],
            receivedAt: fixedDate.addingTimeInterval(60)
        )

        let collected = await box.reports
        #expect(collected.count == 1)
        #expect(delivered == collected[0])
        #expect(delivered.peakMemoryUsageBytes == 2_950 * mib)
        #expect(delivered.crashDiagnosticCount == 1)
        #expect(delivered.correlatedSnapshot == savedSnapshot)
    }

    @Test("PreCrashSurvivabilitySnapshot and MetricKitDiagnosticReport clamp invalid decoded counts")
    func decodableClampsInvalidCounts() throws {
        let snapshotJSON = """
        {
          "schemaVersion": 0,
          "capturedAt": "2023-11-14T22:13:20Z",
          "pressureLevel": 2,
          "thermalLevel": 0,
          "isInBackground": false,
          "residentModelIDs": [],
          "totalResidentModelBytes": 0,
          "activeInferenceCount": -3
        }
        """
        let decodedSnapshot = try PreCrashSurvivabilitySnapshot.decodedJSON(from: Data(snapshotJSON.utf8))
        #expect(decodedSnapshot.schemaVersion == 1)
        #expect(decodedSnapshot.activeInferenceCount == 0)

        let reportJSON = """
        {
          "receivedAt": "2023-11-14T22:13:20Z",
          "crashDiagnosticCount": -5,
          "crashSignalDescriptions": []
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedReport = try decoder.decode(MetricKitDiagnosticReport.self, from: Data(reportJSON.utf8))
        #expect(decodedReport.crashDiagnosticCount == 0)
    }

    @Test("Relaunch attach(to:) and new-session events preserve previous session emergency snapshot for MetricKit correlation")
    func relaunchPreservesPreviousSessionSnapshotForMetricKitCorrelation() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        // Session 1: persist an emergency snapshot right before simulated Jetsam termination.
        let session1Store = CrashSnapshotStore(fileURL: fileURL)
        let previousEmergencySnapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: fixedDate,
            pressureLevel: .emergency,
            thermalLevel: .serious,
            isInBackground: false,
            residentModelIDs: ["llama-3.2-1b-4bit"],
            totalResidentModelBytes: 1_100 * mib,
            activeInferenceCount: 1,
            availableHeadroomBytes: 96 * mib,
            memoryFootprintBytes: 2_904 * mib,
            processMemoryLimitBytes: 3 * gib,
            lastEventSummary: "leaseStopRequested id=llama-3.2-1b-4bit"
        )
        try await session1Store.save(previousEmergencySnapshot)

        // Session 2 (after relaunch): new store attaches to a fresh nominal watchdog and records new-session events.
        let session2Store = CrashSnapshotStore(fileURL: fileURL)
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 6 * gib)
        let watchdog = ResourceWatchdog(
            policy: policy,
            memoryController: SimulatedMemoryController(),
            telemetry: SimulatedTelemetryProvider(
                initialSnapshot: SystemTelemetrySnapshot(
                    timestamp: fixedDate.addingTimeInterval(120),
                    physicalMemoryBytes: 6 * gib,
                    availableHeadroomBytes: 2_700 * mib,
                    memoryFootprintBytes: 300 * mib,
                    processMemoryLimitBytes: 3 * gib,
                    osPressureSignal: .normal,
                    thermalLevel: .nominal,
                    isInBackground: false
                )
            )
        )

        let attachTask = session2Store.attach(to: watchdog)
        defer { attachTask.cancel() }

        let newSessionModel = FakeManagedModel(modelID: "qwen2.5-0.5b-4bit", estimatedMemoryBytes: 550 * mib)
        try await watchdog.withModelLease(newSessionModel, at: fixedDate.addingTimeInterval(125)) {}
        try await Task.sleep(nanoseconds: 50_000_000)

        // Current session file reflects session 2, while MetricKit correlation still receives session 1's emergency snapshot.
        let currentSessionSnapshot = try await session2Store.load()
        #expect(currentSessionSnapshot?.pressureLevel == .nominal)
        #expect(currentSessionSnapshot?.residentModelIDs == ["qwen2.5-0.5b-4bit"])

        let subscriber = MetricKitSurvivabilitySubscriber(store: session2Store) { _ in }
        let report = await subscriber.deliverCorrelatedReport(
            payloadBeginDate: fixedDate.addingTimeInterval(-3600),
            payloadEndDate: fixedDate,
            peakMemoryUsageBytes: 2_950 * mib,
            crashDiagnosticCount: 1,
            crashSignalDescriptions: ["signal=9 reason=jetsam_memory_limit"],
            receivedAt: fixedDate.addingTimeInterval(130)
        )

        #expect(report.correlatedSnapshot == previousEmergencySnapshot)
    }

    @Test("Atomic watchdog snapshot capture maintains residency consistency under concurrent leases and pressure")
    func atomicCaptureMaintainsConsistencyUnderConcurrency() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 6 * gib)
        let watchdog = ResourceWatchdog(
            policy: policy,
            memoryController: SimulatedMemoryController(),
            telemetry: SimulatedTelemetryProvider(
                initialSnapshot: SystemTelemetrySnapshot(
                    timestamp: fixedDate,
                    physicalMemoryBytes: 6 * gib,
                    availableHeadroomBytes: 2_500 * mib,
                    memoryFootprintBytes: 500 * mib,
                    processMemoryLimitBytes: 3 * gib,
                    osPressureSignal: .normal,
                    thermalLevel: .nominal,
                    isInBackground: false
                )
            )
        )
        let store = CrashSnapshotStore(fileURL: fileURL)

        let modelA = FakeManagedModel(modelID: "model-a", estimatedMemoryBytes: 600 * mib)
        let modelB = FakeManagedModel(modelID: "model-b", estimatedMemoryBytes: 600 * mib)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for step in 0..<15 {
                    let handle = step.isMultiple(of: 2) ? modelA : modelB
                    try? await watchdog.withModelLease(handle) {
                        await Task.yield()
                    }
                    if step % 5 == 0 {
                        await watchdog.handleMemoryWarning()
                    }
                }
            }

            group.addTask {
                for _ in 0..<20 {
                    do {
                        let snapshot = try await store.capture(from: watchdog)
                        #expect(snapshot.residentModelIDs.isEmpty == (snapshot.totalResidentModelBytes == 0))
                        #expect(snapshot.residentModelIDs.count == Set(snapshot.residentModelIDs).count)
                    } catch {
                        Issue.record("Unexpected capture failure during concurrent test: \(error)")
                    }
                    await Task.yield()
                }
            }
        }
    }

    @Test("Third-launch report delivery before attach rotates session B ahead of stale session A")
    func thirdLaunchReportDeliveryBeforeAttachSelectsMostRecentPriorSession() async throws {
        let fileURL = makeTempSnapshotURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        // Session A archived in previous slot, Session B saved in current slot.
        let sessionASnapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: fixedDate,
            pressureLevel: .elevated,
            thermalLevel: .nominal,
            isInBackground: false,
            residentModelIDs: ["model-session-a"],
            totalResidentModelBytes: 500 * mib,
            activeInferenceCount: 0
        )
        let sessionBSnapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: fixedDate.addingTimeInterval(600),
            pressureLevel: .emergency,
            thermalLevel: .critical,
            isInBackground: false,
            residentModelIDs: ["model-session-b"],
            totalResidentModelBytes: 1_200 * mib,
            activeInferenceCount: 1
        )

        let sessionAStore = CrashSnapshotStore(fileURL: fileURL)
        try await sessionAStore.save(sessionASnapshot)

        let sessionBStore = CrashSnapshotStore(fileURL: fileURL)
        try await sessionBStore.save(sessionBSnapshot)

        // Session C (third launch): MetricKit delivers report before attach(to:) runs.
        let sessionCStore = CrashSnapshotStore(fileURL: fileURL)
        let subscriber = MetricKitSurvivabilitySubscriber(store: sessionCStore) { _ in }
        let report = await subscriber.deliverCorrelatedReport(
            crashDiagnosticCount: 1,
            receivedAt: fixedDate.addingTimeInterval(660)
        )

        #expect(report.correlatedSnapshot == sessionBSnapshot)
    }
}
