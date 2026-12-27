import SwiftUI
import JetsamGuardCore

#if canImport(UIKit)
import UIKit
#endif

public struct ContentView: View {
    @State private var viewModel = DemoViewModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                autoSuiteSection
                telemetrySection
                manualControlsSection
                logSection
            }
            .navigationTitle("JetsamGuard Probe")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Copy Report") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = viewModel.buildClipboardReport()
                        #endif
                        viewModel.lastStatusMessage = "Copied report to clipboard!"
                    }
                }
            }
            .task {
                viewModel.start()
            }
        }
    }

    private var autoSuiteSection: some View {
        Section("One-Tap On-Device Auto Test") {
            Button {
                viewModel.runAutomatedSuite()
            } label: {
                HStack {
                    if viewModel.isRunningAutoSuite {
                        ProgressView()
                            .padding(.trailing, 6)
                    } else {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                    }
                    Text(viewModel.isRunningAutoSuite ? "Running Auto Suite..." : "Run All Auto Tests")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isRunningAutoSuite)

            if !viewModel.autoTestProgress.isEmpty {
                Text(viewModel.autoTestProgress)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            ForEach(viewModel.autoTestResults) { result in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result.passed ? .green : .red)
                        Text(result.name)
                            .font(.subheadline.bold())
                    }
                    Text(result.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var telemetrySection: some View {
        Section("Live iOS Telemetry") {
            HStack {
                Text("Pressure Level")
                Spacer()
                Text(viewModel.pressureLevel.description.uppercased())
                    .font(.caption.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(pressureColor.opacity(0.2))
                    .foregroundStyle(pressureColor)
                    .clipShape(Capsule())
            }
            metricRow("os_proc_available_memory", DemoViewModel.formatBytes(viewModel.availableHeadroomBytes))
            metricRow("phys_footprint (App)", DemoViewModel.formatBytes(viewModel.footprintBytes))
            metricRow("Physical RAM", DemoViewModel.formatBytes(viewModel.physicalMemoryBytes))
            metricRow("Thermal State", viewModel.thermalLevel.description)
            metricRow("KV Recommendation", viewModel.kvRecommendation.description)
            metricRow(
                "Resident Models",
                "\(viewModel.residentModelIDs.count) (\(DemoViewModel.formatBytes(viewModel.residentModelBytes)))"
            )
            metricRow(
                "Cache Used / Limit",
                "\(DemoViewModel.formatBytes(viewModel.cacheMemoryBytes)) / \(DemoViewModel.formatBytes(viewModel.cacheLimitBytes))"
            )
        }
    }

    private var manualControlsSection: some View {
        Section("Optional: Guard OFF Crash Test") {
            Toggle("JetsamGuard Protection", isOn: $viewModel.isGuardEnabled)
                .tint(.green)

            Button {
                viewModel.loadAndRunModel(holdSeconds: 2.0)
            } label: {
                Label("+ Allocate 512 MiB Model", systemImage: "memorychip")
            }

            Button(role: .destructive) {
                viewModel.clearAll()
            } label: {
                Label("Release All Buffers & Clear Cache", systemImage: "trash")
            }

            Text(viewModel.lastStatusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var logSection: some View {
        Section("Watchdog Event Stream (\(viewModel.eventLogs.count))") {
            if viewModel.eventLogs.isEmpty {
                Text("No events yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(viewModel.eventLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private var pressureColor: Color {
        switch viewModel.pressureLevel {
        case .nominal: return .green
        case .elevated: return .orange
        case .critical: return .red
        case .emergency: return .purple
        }
    }
}
