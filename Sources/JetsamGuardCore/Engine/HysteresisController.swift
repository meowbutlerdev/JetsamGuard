import Foundation

/// Anti-flapping hysteresis controller for `PressureLevel` transitions.
///
/// - Escalation (worse pressure): **immediate**.
/// - De-escalation (recovery to lower pressure): requires raw pressure to remain strictly lower
///   than `currentLevel` continuously for at least `recoveryCooldownSeconds`.
public struct HysteresisController: Sendable, Equatable {
    public private(set) var currentLevel: PressureLevel
    public let recoveryCooldownSeconds: TimeInterval
    private var recoveryStartedAt: Date?

    public init(
        initialLevel: PressureLevel = .nominal,
        recoveryCooldownSeconds: TimeInterval = 5.0
    ) {
        self.currentLevel = initialLevel
        self.recoveryCooldownSeconds = max(0.0, recoveryCooldownSeconds)
        self.recoveryStartedAt = nil
    }

    /// Result of evaluating a new raw pressure reading at timestamp `now`.
    public struct Transition: Sendable, Equatable {
        public let previous: PressureLevel
        public let current: PressureLevel
        public var didChange: Bool { previous != current }
    }

    /// Feeds a new instantaneous `rawLevel` at `now` and returns the resulting transition.
    @discardableResult
    public mutating func evaluate(rawLevel: PressureLevel, at now: Date) -> Transition {
        let previous = currentLevel

        // Escalation is always immediate and cancels any pending recovery timer.
        if rawLevel > currentLevel {
            currentLevel = rawLevel
            recoveryStartedAt = nil
            return Transition(previous: previous, current: currentLevel)
        }

        // Same level cancels any pending recovery timer (prevents flapping).
        if rawLevel == currentLevel {
            recoveryStartedAt = nil
            return Transition(previous: previous, current: currentLevel)
        }

        // rawLevel < currentLevel: require sustained recovery for recoveryCooldownSeconds.
        if recoveryCooldownSeconds == 0 {
            currentLevel = rawLevel
            recoveryStartedAt = nil
            return Transition(previous: previous, current: currentLevel)
        }

        if let startedAt = recoveryStartedAt {
            let elapsed = now.timeIntervalSince(startedAt)
            if elapsed >= recoveryCooldownSeconds {
                currentLevel = rawLevel
                recoveryStartedAt = nil
            }
        } else {
            recoveryStartedAt = now
        }

        return Transition(previous: previous, current: currentLevel)
    }

    /// Forces an immediate escalation (e.g., on `didReceiveMemoryWarning`) without bypassing higher levels.
    @discardableResult
    public mutating func forceAtLeast(_ minimumLevel: PressureLevel) -> Transition {
        let previous = currentLevel
        if minimumLevel > currentLevel {
            currentLevel = minimumLevel
            recoveryStartedAt = nil
        }
        return Transition(previous: previous, current: currentLevel)
    }
}
