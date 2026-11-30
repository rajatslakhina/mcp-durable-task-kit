/// Saturating `Int64` arithmetic.
///
/// Every duration and timestamp in this package is `Int64` milliseconds, and all of them
/// come from places the client does not control: a server's `ttlMs` and `pollIntervalMs`,
/// a wall clock that can jump, a persisted record from an older build. Every sum, difference
/// and product of those values goes through these helpers, so none of them can trap.
enum Saturating {
    static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return result }
        return b > 0 ? .max : .min
    }

    static func subtract(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.subtractingReportingOverflow(b)
        guard overflow else { return result }
        return b > 0 ? .min : .max
    }

    static func multiply(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.multipliedReportingOverflow(by: b)
        guard overflow else { return result }
        return (a < 0) == (b < 0) ? .max : .min
    }

    /// `value + 1`, stopping at `Int.max` instead of trapping.
    static func increment(_ value: Int) -> Int {
        value == .max ? .max : value + 1
    }
}
