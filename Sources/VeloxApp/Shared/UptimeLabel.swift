import SwiftUI

/// Native uptime text ("12 seconds" → "5 minutes") since `since`, re-rendered by a
/// `TimelineView` on `UptimeTickSchedule`: second ticks only during the first minute,
/// minute ticks after — and only while visible, so settled rows never churn per second.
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

/// Tick schedule matching the label's resolution: every second while in the first
/// minute of uptime (the only window where seconds are rendered), then once a minute.
struct UptimeTickSchedule: TimelineSchedule {
    let start: Date

    func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
        let cutover = start.addingTimeInterval(60)
        var next = startDate
        return AnyIterator {
            defer { next = next.addingTimeInterval(next < cutover ? 1 : 60) }
            return next
        }
    }
}
