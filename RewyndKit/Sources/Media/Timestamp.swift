import Foundation

/// A point on a monotonic clock of the local device, in nanoseconds.
///
/// Timestamps from different devices are never compared with each other: the delay is
/// measured against the monitor's own clock, so device clocks need not be in sync.
public struct Timestamp: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var nanoseconds: Int64

    public init(nanoseconds: Int64) {
        self.nanoseconds = nanoseconds
    }

    public static let zero = Timestamp(nanoseconds: 0)

    public static func < (lhs: Timestamp, rhs: Timestamp) -> Bool {
        lhs.nanoseconds < rhs.nanoseconds
    }

    public static func + (lhs: Timestamp, rhs: Duration) -> Timestamp {
        Timestamp(nanoseconds: lhs.nanoseconds + rhs.nanoseconds)
    }

    public static func - (lhs: Timestamp, rhs: Duration) -> Timestamp {
        Timestamp(nanoseconds: lhs.nanoseconds - rhs.nanoseconds)
    }

    public static func - (lhs: Timestamp, rhs: Timestamp) -> Duration {
        .nanoseconds(lhs.nanoseconds - rhs.nanoseconds)
    }

    public var description: String {
        String(format: "%.3fs", Double(nanoseconds) / 1e9)
    }
}

extension Duration {
    /// The duration in whole nanoseconds (saturating at the Int64 range).
    public var nanoseconds: Int64 {
        let (seconds, attoseconds) = components
        let (scaled, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return seconds < 0 ? .min : .max }
        return scaled + attoseconds / 1_000_000_000
    }

    /// The duration in seconds as a floating point number.
    public var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

/// Source of the current time, injectable for tests.
public protocol MonotonicClock: Sendable {
    func now() -> Timestamp
}

/// The device's monotonic clock. Keeps counting while the device sleeps.
public struct SystemClock: MonotonicClock {
    public init() {}

    public func now() -> Timestamp {
        Timestamp(nanoseconds: Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)))
    }
}
