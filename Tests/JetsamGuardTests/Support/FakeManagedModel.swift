import Foundation
import JetsamGuardCore

/// Deterministic test model handle tracking residency, active inference state, and unload counts.
public actor FakeManagedModel: ManagedModelHandle {
    public nonisolated let modelID: String
    public nonisolated let estimatedMemoryBytes: UInt64

    private var _isInUse: Bool = false
    public private(set) var isLoaded: Bool = true
    public private(set) var unloadCount: Int = 0
    public private(set) var unloadTimestamps: [Date] = []
    private let unloadDelayNanoseconds: UInt64

    public init(
        modelID: String,
        estimatedMemoryBytes: UInt64,
        unloadDelayNanoseconds: UInt64 = 0
    ) {
        self.modelID = modelID
        self.estimatedMemoryBytes = estimatedMemoryBytes
        self.unloadDelayNanoseconds = unloadDelayNanoseconds
    }

    public var isInUse: Bool {
        _isInUse
    }

    public func setInUse(_ value: Bool) {
        _isInUse = value
    }

    public func markReloaded() {
        isLoaded = true
    }

    public func unload() async {
        if unloadDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: unloadDelayNanoseconds)
        }
        isLoaded = false
        unloadCount += 1
        unloadTimestamps.append(Date())
    }
}
