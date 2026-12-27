import Foundation

/// Abstraction over a loaded or loadable on-device model managed by `ResourceWatchdog`.
public protocol ManagedModelHandle: Sendable {
    /// Unique identifier for the model (e.g., `"mlx-community/Llama-3.2-3B-Instruct-4bit"`).
    var modelID: String { get }

    /// Estimated resident memory footprint in bytes (weights + runtime buffers).
    var estimatedMemoryBytes: UInt64 { get }

    /// Whether the model is currently executing inference or otherwise pinned by caller state.
    var isInUse: Bool { get async }

    /// Releases the model's weights and associated memory. Must be idempotent.
    func unload() async
}
