import Foundation
import HuggingFace
import Tokenizers
import MLX
import MLXLLM
import MLXLMCommon
import MLXHuggingFace
import JetsamGuardCore

/// Preset small 4-bit MLX models sized to run safely on iPhone 14 Pro (6 GB RAM / ~3.0 GiB Jetsam ceiling).
public struct MLXModelSpec: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let estimatedMemoryBytes: UInt64

    public static let qwen05B = MLXModelSpec(
        id: "mlx-community/Qwen2.5-0.5B-Instruct-4bit",
        displayName: "Qwen 2.5 0.5B (4-bit, ~550 MiB)",
        estimatedMemoryBytes: 550 * 1024 * 1024
    )

    public static let llama1B = MLXModelSpec(
        id: "mlx-community/Llama-3.2-1B-Instruct-4bit",
        displayName: "Llama 3.2 1B (4-bit, ~950 MiB)",
        estimatedMemoryBytes: 950 * 1024 * 1024
    )

    public static let gemma1B = MLXModelSpec(
        id: "mlx-community/gemma-3-1b-it-qat-4bit",
        displayName: "Gemma 3 1B QAT (4-bit, ~900 MiB)",
        estimatedMemoryBytes: 900 * 1024 * 1024
    )

    public static let allPresets: [MLXModelSpec] = [qwen05B, llama1B, gemma1B]
}

/// Real `ManagedModelHandle` wrapping an `mlx-swift-lm` `ModelContainer`.
/// Releasing `container = nil` inside `unload()` frees real MLX Metal weight tensors on device.
public actor MLXManagedModel: ManagedModelHandle {
    public nonisolated let modelID: String
    public nonisolated let displayName: String
    public nonisolated let estimatedMemoryBytes: UInt64

    private var container: ModelContainer?
    private var _isInUse: Bool = false
    public private(set) var unloadCount: Int = 0

    public init(spec: MLXModelSpec) {
        self.modelID = spec.id
        self.displayName = spec.displayName
        self.estimatedMemoryBytes = spec.estimatedMemoryBytes
    }

    public var isInUse: Bool {
        _isInUse
    }

    public var isLoaded: Bool {
        container != nil
    }

    public func setInUse(_ value: Bool) {
        _isInUse = value
    }

    /// Downloads (if not cached) and loads the real MLX model container into Unified Memory.
    public func loadIfNeeded(
        progressHandler: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ModelContainer {
        if let existing = container {
            return existing
        }
        let config = ModelConfiguration(id: modelID)
        let loaded = try await #huggingFaceLoadModelContainer(
            configuration: config,
            progressHandler: { progress in
                progressHandler(progress.fractionCompleted)
            }
        )
        self.container = loaded
        return loaded
    }

    /// Releases the `ModelContainer` reference so MLX frees the model weights on next cache clear.
    public func unload() async {
        container = nil
        unloadCount += 1
    }
}
