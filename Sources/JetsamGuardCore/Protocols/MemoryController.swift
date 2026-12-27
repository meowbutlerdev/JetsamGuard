import Foundation

/// Abstraction over MLX GPU/buffer memory controls (`MLX.Memory.cacheLimit`, `clearCache`, `activeMemory`, `cacheMemory`).
///
/// Implementing this protocol lets `JetsamGuardCore` remain 100% dependency-free while controlling
/// `mlx-swift` memory budgets through a ~10-line bridge in the host app.
public protocol MemoryController: Sendable {
    /// Currently allocated active tensor/model memory in bytes.
    func currentActiveMemoryBytes() async -> UInt64

    /// Currently retained GPU/allocator cache memory in bytes.
    func currentCacheMemoryBytes() async -> UInt64

    /// Current configured cache limit in bytes.
    func currentCacheLimitBytes() async -> UInt64

    /// Updates the runtime GPU/allocator cache limit in bytes.
    func setCacheLimitBytes(_ bytes: UInt64) async

    /// Immediately clears retained allocator/GPU caches.
    func clearCache() async
}
