import Foundation

/// Wall time, waiting, and the time zone of tool output, replaceable in tests.
///
/// Mechanisms that poll against deadlines take one of these so a test can drive time forward
/// without sleeping. ``system`` uses `Date()`, `Task.sleep(for:)`, and the host's time zone.
public struct AutomationClock: Sendable {
    /// The current time.
    public let now: @Sendable () -> Date
    /// Waits for a duration; must throw `CancellationError` when the task is cancelled.
    public let sleep: @Sendable (Duration) async throws -> Void
    /// The zone tools such as `log show` write their timestamps in.
    public let timeZone: TimeZone

    /// Creates a clock.
    ///
    /// The closures are required rather than defaulted: with Swift 6.3, a defaulted async closure
    /// argument of a public initializer aborts when invoked from another module.
    public init(
        now: @escaping @Sendable () -> Date,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        timeZone: TimeZone
    ) {
        self.now = now
        self.sleep = sleep
        self.timeZone = timeZone
    }

    /// The host's clock.
    public static let system = AutomationClock(
        now: { Date() },
        sleep: { duration in try await Task.sleep(for: duration) },
        timeZone: .current
    )

    /// Seconds from now until `deadline`; negative once it has passed.
    public func secondsLeft(until deadline: Date) -> Double {
        deadline.timeIntervalSince(now())
    }
}

extension Duration {
    /// The duration in seconds, as a `TimeInterval`.
    package var timeInterval: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
