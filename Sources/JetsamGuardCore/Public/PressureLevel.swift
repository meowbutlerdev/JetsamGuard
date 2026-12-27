import Foundation

/// Four-level memory and Jetsam pressure state machine.
public enum PressureLevel: Int, Sendable, Codable, Comparable, Hashable, CaseIterable, CustomStringConvertible {
    case nominal = 0
    case elevated = 1
    case critical = 2
    case emergency = 3

    public static func < (lhs: PressureLevel, rhs: PressureLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        switch self {
        case .nominal: return "nominal"
        case .elevated: return "elevated"
        case .critical: return "critical"
        case .emergency: return "emergency"
        }
    }
}

/// Platform-agnostic thermal state mirroring `ProcessInfo.ThermalState`.
public enum ThermalLevel: Int, Sendable, Codable, Comparable, Hashable, CaseIterable, CustomStringConvertible {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        switch self {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        }
    }
}

/// Operating system memory pressure notification level.
public enum OSMemoryPressureSignal: Int, Sendable, Codable, Comparable, Hashable, CaseIterable, CustomStringConvertible {
    case normal = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: OSMemoryPressureSignal, rhs: OSMemoryPressureSignal) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        switch self {
        case .normal: return "normal"
        case .warning: return "warning"
        case .critical: return "critical"
        }
    }
}
