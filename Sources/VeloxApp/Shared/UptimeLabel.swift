import SwiftUI

/// Native uptime text ("12 seconds" → "5 minutes") since `since`, re-rendered by a
/// `TimelineView` only when the text changes, and only while visible.
/// Shared by container and VM rows; callers add their own prefix/suffix.
struct UptimeLabel: View {
    let since: Date
    var prefix: String = ""
    var suffix: String = ""

    var body: some View {
        TimelineView(UptimeTickSchedule(start: since)) { context in
            Text(verbatim: prefix + Format.containerUptime(since: since, now: context.date) + suffix)
        }
    }
}

/// One entry per text change (`Format.nextUptimeChange`), measured from `start`: per
/// second in the first minute, then per minute, per hour, per day.
struct UptimeTickSchedule: TimelineSchedule {
    let start: Date

    func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
        var next = startDate
        return AnyIterator {
            defer { next = Format.nextUptimeChange(since: start, after: next) }
            return next
        }
    }
}
