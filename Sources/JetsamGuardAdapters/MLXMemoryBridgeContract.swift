import Foundation
import JetsamGuardCore

/// Lightweight closure-based `MemoryController` bridge that connects `mlx-swift` (`MLX.Memory` / `MLX.GPU`)
/// to `JetsamGuard` in under 10 lines of code without forcing `mlx-swift` as a package dependency.
///
/// ### Copy-Paste `mlx-swift` Integration (Host App)
/// ```swift
/// import MLX
/// import JetsamGuardAdapters
///
/// let mlxMemoryBridge = ClosureMLXMemoryController(
///     activeMemory: { UInt64(max(0, MLX.Memory.activeMemory)) },
///     cacheMemory: { UInt64(max(0, MLX.Memory.cacheMemory)) },
///     getCacheLimit: { UInt64(max(0, MLX.Memory.cacheLimit)) },
///     setCacheLimit: { MLX.Memory.cacheLimit = Int(min($0, UInt64(Int.max))) },
///     clearCache: { MLX.Memory.clearCache() }
/// )
/// ```
public final class ClosureMLXMemoryController: MemoryController, @unchecked Sendable {
    private let activeMemoryHandler: @Sendable () async -> UInt64
    private let cacheMemoryHandler: @Sendable () async -> UInt64
    private let getCacheLimitHandler: @Sendable () async -> UInt64
    private let setCacheLimitHandler: @Sendable (UInt64) async -> Void
    private let clearCacheHandler: @Sendable () async -> Void

    public init(
        activeMemory: @escaping @Sendable () async -> UInt64,
        cacheMemory: @escaping @Sendable () async -> UInt64,
        getCacheLimit: @escaping @Sendable () async -> UInt64,
        setCacheLimit: @escaping @Sendable (UInt64) async -> Void,
        clearCache: @escaping @Sendable () async -> Void
    ) {
        self.activeMemoryHandler = activeMemory
        self.cacheMemoryHandler = cacheMemory
        self.getCacheLimitHandler = getCacheLimit
        self.setCacheLimitHandler = setCacheLimit
        self.clearCacheHandler = clearCache
    }

    public func currentActiveMemoryBytes() async -> UInt64 {
        await activeMemoryHandler()
    }

    public func currentCacheMemoryBytes() async -> UInt64 {
        await cacheMemoryHandler()
    }

    public func currentCacheLimitBytes() async -> UInt64 {
        await getCacheLimitHandler()
    }

    public func setCacheLimitBytes(_ bytes: UInt64) async {
        await setCacheLimitHandler(bytes)
    }

    public func clearCache() async {
        await clearCacheHandler()
    }
}

/// No-op `MemoryController` for diagnostics, CLI runs, or apps that only use Apple `FoundationModels`
/// without a local `mlx-swift` runtime.
public actor NoOpMemoryController: MemoryController {
    private var limitBytes: UInt64

    public init(initialCacheLimitBytes: UInt64 = 0) {
        self.limitBytes = initialCacheLimitBytes
    }

    public func currentActiveMemoryBytes() async -> UInt64 { 0 }
    public func currentCacheMemoryBytes() async -> UInt64 { 0 }
    public func currentCacheLimitBytes() async -> UInt64 { limitBytes }
    public func setCacheLimitBytes(_ bytes: UInt64) async { limitBytes = bytes }
    public func clearCache() async {}
}
