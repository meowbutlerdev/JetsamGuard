import SwiftUI
import JetsamGuardCore

#if canImport(UIKit)
import UIKit
#endif

public struct MLXContentView: View {
    @State private var viewModel = MLXDemoViewModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                telemetrySection
                inferenceSection
                outputSection
                logSection
            }
            .navigationTitle("JetsamGuard + MLX")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Copy Report") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = viewModel.buildClipboardReport()
                        #endif
                        viewModel.lastStatus = "Copied MLX report to clipboard!"
                    }
                }
            }
            .task {
                viewModel.start()
            }
        }
    }

    private var telemetrySection: some View {
        Section("Live iOS + MLX GPU Telemetry") {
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
            metricRow("os_proc_available_memory", "\(MLXDemoViewModel.formatBytes(viewModel.availableHeadroomBytes)) (\(viewModel.headroomPercent)%)")
            metricRow("phys_footprint (App)", MLXDemoViewModel.formatBytes(viewModel.footprintBytes))
            metricRow("MLX.Memory.activeMemory", MLXDemoViewModel.formatBytes(viewModel.mlxActiveBytes))
            metricRow(
                "MLX.Memory.cache / limit",
                "\(MLXDemoViewModel.formatBytes(viewModel.mlxCacheBytes)) / \(MLXDemoViewModel.formatBytes(viewModel.mlxCacheLimitBytes))"
            )
            metricRow("Thermal / KV Policy", "\(viewModel.thermalLevel.description) / \(viewModel.kvRecommendation.description)")
            metricRow("Resident Models", "\(viewModel.residentModelIDs.count) (\(MLXDemoViewModel.formatBytes(viewModel.residentModelBytes)))")
        }
    }

    private var inferenceSection: some View {
        Section("Real On-Device MLX LLM Inference") {
            Picker("Model", selection: $viewModel.selectedSpec) {
                ForEach(MLXModelSpec.allPresets) { spec in
                    Text(spec.displayName).tag(spec)
                }
            }

            TextField("Prompt", text: $viewModel.promptText, axis: .vertical)
                .lineLimit(2...4)

            if viewModel.downloadProgress > 0 && viewModel.downloadProgress < 1.0 {
                ProgressView(value: viewModel.downloadProgress) {
                    Text("Downloading model weights: \(Int(viewModel.downloadProgress * 100))%")
                        .font(.caption)
                }
            }

            Button {
                viewModel.runRealInference()
            } label: {
                HStack {
                    if viewModel.isGenerating {
                        ProgressView().padding(.trailing, 6)
                    } else {
                        Image(systemName: "sparkles")
                    }
                    Text(viewModel.isGenerating ? "Running MLX Inference..." : "Load & Generate (withModelLease)")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isGenerating)

            Button {
                viewModel.runSequentialSwitchTest()
            } label: {
                Label("Run 3-Model Sequential Switch (Qwen → Llama → Gemma)", systemImage: "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isGenerating)

            Button(role: .destructive) {
                viewModel.triggerMemoryWarning()
            } label: {
                Label("Trigger iOS Memory Warning (Evict & Clear MLX Cache)", systemImage: "exclamationmark.triangle")
            }

            Text(viewModel.lastStatus)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var outputSection: some View {
        Group {
            if !viewModel.sequentialSwitchResults.isEmpty {
                Section("3-Model Switch Test Results (#498)") {
                    ForEach(Array(viewModel.sequentialSwitchResults.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }

            Section("LLM Output") {
                if viewModel.generatedOutput.isEmpty {
                    Text("Generated tokens will stream here.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(viewModel.generatedOutput)
                        .font(.body)
                        .textSelection(.enabled)
                }
            }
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
                .font(.system(.footnote, design: .monospaced))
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
