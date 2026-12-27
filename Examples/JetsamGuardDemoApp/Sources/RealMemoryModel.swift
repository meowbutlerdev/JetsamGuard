import Foundation
import JetsamGuardCore

#if canImport(Metal)
import Metal
#endif

/// RAII wrapper around a page-aligned raw heap allocation that touches every 4 KiB page
/// so iOS accounts the real physical pages in `phys_footprint`.
private final class OwnedPageBuffer: @unchecked Sendable {
    private let raw: UnsafeMutableRawBufferPointer
    let byteCount: Int

    init(byteCount: Int, fillPattern: UInt8) {
        self.byteCount = byteCount
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: byteCount, alignment: 4096)
        if let base = buffer.baseAddress {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            var pattern = fillPattern
            while offset < byteCount {
                bytes[offset] = pattern
                pattern &+= 1
                offset += 4096
            }
        }
        self.raw = buffer
    }

    deinit {
        raw.deallocate()
    }
}

/// Allocates real physical memory (dirty heap pages + optional Metal buffer) so iOS `phys_footprint`
/// and `os_proc_available_memory()` respond authentically on physical devices like iPhone 14 Pro.
public actor RealMemoryModel: ManagedModelHandle {
    public nonisolated let modelID: String
    public nonisolated let estimatedMemoryBytes: UInt64
    public nonisolated let usesMetalBuffer: Bool

    private var _isInUse: Bool = false
    private var heapStorage: OwnedPageBuffer?
    #if canImport(Metal)
    private var metalBuffer: (any MTLBuffer)?
    #endif

    public private(set) var isLoaded: Bool = false
    public private(set) var unloadCount: Int = 0

    public init(
        modelID: String,
        sizeMiB: Int,
        usesMetalBuffer: Bool = true
    ) {
        self.modelID = modelID
        self.estimatedMemoryBytes = UInt64(max(1, sizeMiB)) * 1024 * 1024
        self.usesMetalBuffer = usesMetalBuffer
    }

    public var isInUse: Bool {
        _isInUse
    }

    public func setInUse(_ value: Bool) {
        _isInUse = value
    }

    /// Commits real physical pages (4 KiB stride writes) so the OS accounts them in `phys_footprint`.
    public func allocateIfNeeded() {
        guard !isLoaded else { return }
        let byteCount = Int(estimatedMemoryBytes)

        #if canImport(Metal)
        if usesMetalBuffer,
           let device = MTLCreateSystemDefaultDevice(),
           let buffer = device.makeBuffer(length: byteCount, options: .storageModeShared)
        {
            let ptr = buffer.contents()
            let bytes = ptr.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            var pattern: UInt8 = 0xA5
            while offset < byteCount {
                bytes[offset] = pattern
                pattern &+= 1
                offset += 4096
            }
            self.metalBuffer = buffer
            self.isLoaded = true
            return
        }
        #endif

        self.heapStorage = OwnedPageBuffer(byteCount: byteCount, fillPattern: 0xA5)
        self.isLoaded = true
    }

    public func unload() async {
        #if canImport(Metal)
        metalBuffer = nil
        #endif
        heapStorage = nil
        isLoaded = false
        unloadCount += 1
    }
}

/// Real-memory `MemoryController` simulating MLX GPU cache allocation & reclamation on device.
public actor DemoMetalCacheController: MemoryController {
    private var cacheLimitBytes: UInt64
    private var cacheBuffers: [OwnedPageBuffer] = []
    private var currentCacheBytes: UInt64 = 0
    private var activeBytesProvider: @Sendable () async -> UInt64

    public init(
        initialCacheLimitBytes: UInt64,
        activeBytesProvider: @escaping @Sendable () async -> UInt64
    ) {
        self.cacheLimitBytes = initialCacheLimitBytes
        self.activeBytesProvider = activeBytesProvider
    }

    public func currentActiveMemoryBytes() async -> UInt64 {
        await activeBytesProvider()
    }

    public func currentCacheMemoryBytes() async -> UInt64 {
        currentCacheBytes
    }

    public func currentCacheLimitBytes() async -> UInt64 {
        cacheLimitBytes
    }

    public func setCacheLimitBytes(_ bytes: UInt64) async {
        cacheLimitBytes = bytes
        trimCacheToLimit()
    }

    public func clearCache() async {
        cacheBuffers.removeAll()
        currentCacheBytes = 0
    }

    /// Simulates MLX retaining GPU/KV allocator cache up to `cacheLimitBytes` after an inference pass.
    public func retainSimulatedCache(megabytes: Int) {
        let targetBytes = UInt64(max(0, megabytes)) * 1024 * 1024
        guard targetBytes > 0, currentCacheBytes < cacheLimitBytes else { return }
        let allocBytes = Int(min(targetBytes, cacheLimitBytes - currentCacheBytes))
        guard allocBytes > 0 else { return }

        cacheBuffers.append(OwnedPageBuffer(byteCount: allocBytes, fillPattern: 0x5A))
        currentCacheBytes &+= UInt64(allocBytes)
    }

    private func trimCacheToLimit() {
        while currentCacheBytes > cacheLimitBytes, let oldest = cacheBuffers.first {
            cacheBuffers.removeFirst()
            let size = UInt64(oldest.byteCount)
            currentCacheBytes = currentCacheBytes > size ? (currentCacheBytes - size) : 0
        }
    }
}
