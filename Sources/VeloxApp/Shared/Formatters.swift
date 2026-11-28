import Foundation

/// Shared display formatters for the dashboards. Main-actor isolated because the
/// underlying Foundation formatters are not thread-safe and every caller is a
/// SwiftUI view.
@MainActor
enum Format {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.allowsNonnumericFormatting = false
        return f
    }()

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static let duration: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.day, .hour, .minute]
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return f
    }()

    // Cache like the formatters above — `ISO8601DateFormatter` is expensive to build and
    // `age(iso:)` was allocating one per call (it runs per volume table row).
    private static let iso8601 = ISO8601DateFormatter()

    static func bytes(_ value: Int64) -> String { byteFormatter.string(fromByteCount: value) }
    static func bytes(_ value: UInt64) -> String { byteFormatter.string(fromByteCount: Int64(clamping: value)) }

    /// Relative age from a Unix epoch (e.g. "3 days ago").
    static func age(epoch: Int) -> String {
        guard epoch > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        return relative.localizedString(for: date, relativeTo: Date())
    }

    /// Relative age from an ISO-8601 string.
    static func age(iso: String?) -> String {
        guard let iso, let date = iso8601.date(from: iso) else { return "—" }
        return relative.localizedString(for: date, relativeTo: Date())
    }

    /// Elapsed time since `date` as a compact duration (e.g. "5m", "1h 3m") —
    /// used for engine uptime, which is a duration rather than a relative date.
    static func uptime(since date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        return duration.string(from: seconds) ?? "—"
    }

    /// Container uptime with Docker's tier structure but plain numeric wording (no
    /// "About a minute" / "Less than a minute"): seconds only inside the first
    /// minute, then a single coarse unit — "1 minute", "26 hours", "3 weeks". Pure
    /// in `now` so a TimelineView ticking on `nextUptimeChange` drives it.
    static func containerUptime(since start: Date, now: Date) -> String {
        let seconds = max(1, Int(now.timeIntervalSince(start)))
        let minutes = seconds / 60
        let hours = seconds / 3600
        switch true {
        case seconds < 60:     return plural(seconds, "second")
        case minutes < 60:     return plural(minutes, "minute")
        case hours < 48:       return plural(hours, "hour")
        case hours < 24*7*2:   return plural(hours / 24, "day")
        case hours < 24*30*2:  return plural(hours / 24 / 7, "week")
        case hours < 24*365*2: return plural(hours / 24 / 30, "month")
        default:               return plural(hours / 24 / 365, "year")
        }
    }

    /// The first instant after `date` at which `containerUptime(since:now:)` can read
    /// differently: the next whole second under a minute, minute under an hour, hour under
    /// 48 hours, then day (every coarser unit and tier edge falls on a day boundary).
    nonisolated static func nextUptimeChange(since start: Date, after date: Date) -> Date {
        let elapsed = date.timeIntervalSince(start)
        let unit: TimeInterval = switch elapsed {
        case ..<60:        1
        case ..<3600:      60
        case ..<(48*3600): 3600
        default:           86_400
        }
        // The label floors to 1 s, so the first change is at 2 s.
        let steps = max((elapsed / unit).rounded(.down) + 1, unit == 1 ? 2 : 1)
        let next = start.addingTimeInterval(steps * unit)
        return next > date ? next : next.addingTimeInterval(unit)
    }

    /// CPU usage as a whole percentage, rounded to nearest ("140%" for 1.4 cores).
    nonisolated static func cpu(_ percent: Double) -> String {
        percent.isFinite ? "\(Int(percent.rounded()))%" : "—"
    }

    /// A 0…1 fraction as a whole percentage, rounded down ("40%").
    nonisolated static func percent(_ fraction: Double) -> String { "\(Int(fraction * 100))%" }

    /// A path with the home directory as `~`.
    nonisolated static func tildePath(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    private static func plural(_ n: Int, _ unit: String) -> String {
        "\(n) \(unit)\(n == 1 ? "" : "s")"
    }
}
