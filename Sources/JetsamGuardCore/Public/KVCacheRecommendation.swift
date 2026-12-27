import Foundation

/// Recommended KV cache strategy for on-device LLM inference under current resource conditions.
public enum KVCacheRecommendation: Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
    /// Full-precision unbounded KV cache allowed.
    case unbounded
    /// Quantized KV cache (e.g., 4-bit) recommended to curb memory growth.
    case quantized(bits: Int)
    /// Rotating/sliding-window KV cache bounded to `maxTokens`.
    case rotating(maxTokens: Int)
    /// Local inference should be suspended or routed to a fallback path.
    case suspendLocal

    /// Ordering rank used to pick the stricter of two recommendations.
    public var restrictionRank: Int {
        switch self {
        case .unbounded:
            return 0
        case .quantized:
            return 1
        case .rotating:
            return 2
        case .suspendLocal:
            return 3
        }
    }

    /// Returns the more restrictive recommendation between `self` and `other`.
    public func stricter(than other: KVCacheRecommendation) -> KVCacheRecommendation {
        if self.restrictionRank > other.restrictionRank {
            return self
        }
        if other.restrictionRank > self.restrictionRank {
            return other
        }
        switch (self, other) {
        case let (.quantized(lhsBits), .quantized(rhsBits)):
            return .quantized(bits: min(lhsBits, rhsBits))
        case let (.rotating(lhsMax), .rotating(rhsMax)):
            return .rotating(maxTokens: min(lhsMax, rhsMax))
        default:
            return self
        }
    }

    public var description: String {
        switch self {
        case .unbounded:
            return "unbounded"
        case let .quantized(bits):
            return "quantized(bits: \(bits))"
        case let .rotating(maxTokens):
            return "rotating(maxTokens: \(maxTokens))"
        case .suspendLocal:
            return "suspendLocal"
        }
    }
}
