import Foundation

/// The one "report progress at most once per whole percent" filter: downloads, disk copies and
/// installs feed it raw fractions and forward only the values it returns.
public struct PercentThrottle: Sendable {
    private var last = -1

    public init() {}

    /// The fraction rounded down to a whole percent (clamped to 0…1), or nil when that percent
    /// was already reported.
    public mutating func step(_ fraction: Double) -> Double? {
        let pct = Int(min(1, max(0, fraction)) * 100)
        guard pct != last else { return nil }
        last = pct
        return Double(pct) / 100
    }
}
