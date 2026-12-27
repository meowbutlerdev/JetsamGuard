import Foundation
import JetsamGuardCore

/// Deterministic in-memory mock of `MemoryController` recording every `setCacheLimitBytes` and `clearCache` invocation.
public actor SimulatedMemoryController: MemoryController {
    private var activeMemoryBytes: UInt64
    private var cacheMemoryBytes: UInt64
    private var cacheLimitBytes: UInt64

    public private(set) var cacheLimitHistory: [UInt64] = []
    public private(set) var clearCacheCallCount: Int = 0

    public init(
        activeMemoryBytes: UInt64 = 0,
        cacheMemoryBytes: UInt64 = 128 * 1024 * 1024,
        initialCacheLimitBytes: UInt64 = 512 * 1024 * 1024
    ) {
        self.activeMemoryBytes = activeMemoryBytes
        self.cacheMemoryBytes = cacheMemoryBytes
        self.cacheLimitBytes = initialCacheLimitBytes
    }

    public func currentActiveMemoryBytes() async -> UInt64 {
        activeMemoryBytes
    }

    public func currentCacheMemoryBytes() async -> UInt64 {
        cacheMemoryBytes
    }

    public func currentCacheLimitBytes() async -> UInt64 {
        cacheLimitBytes
    }

    public func setCacheLimitBytes(_ bytes: UInt64) async {
        cacheLimitBytes = bytes
        cacheLimitHistory.append(bytes)
        if cacheMemoryBytes > bytes {
            cacheMemoryBytes = bytes
        }
    }

    public func clearCache() async {
        clearCacheCallCount += 1
        cacheMemoryBytes = 0
    }

    public func setSimulatedActiveMemory(_ bytes: UInt64) {
        activeMemoryBytes = bytes
    }

    public func setSimulatedCacheMemory(_ bytes: UInt64) {
        cacheMemoryBytes = bytes
    }
}
