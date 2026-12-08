import AppKit
import SwiftUI
import VeloxCore

/// Shared visual tokens so the dashboards read as one app rather than a pile of
/// default tables. Spacing, radii, and the card surfaces all come from here.
enum Theme {
    static let cardRadius: CGFloat = 12
    static let cardPadding: CGFloat = 14
    static let gridSpacing: CGFloat = 12
    static let pagePadding: CGFloat = 20
    static let bannerPadding = EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)

    /// Content background that sits one step above the window — the card fill.
    static var cardFill: Color { Color(nsColor: .controlBackgroundColor) }
    static var hairline: Color { Color(nsColor: .separatorColor) }

    /// Terminal-style console surface for the log views: a FIXED dark background
    /// (like Terminal/iTerm, regardless of system appearance) with fixed light
    /// default text — logs read the way developers expect, and ANSI colors sit on
    /// the background they were designed for. Never use adaptive label colors on
    /// this surface: in light mode they'd render black-on-dark.
    static let consoleBackground = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.089, alpha: 1)
    static let consoleText = NSColor(calibratedWhite: 0.88, alpha: 1)
}

extension View {
    /// Hide the horizontal scroll bar of the nearest AppKit table behind this view.
    /// Inspector show/hide resizes the table mid-animation, and AppKit flashes the
    /// horizontal overlay scroller while the content is briefly wider than the
    /// clip — reads as a glitch. Sideways trackpad scrolling still works when
    /// columns genuinely overflow; only the indicator and the sideways rubber-band
    /// are suppressed. (SwiftUI's `.scrollIndicators` doesn't reach Table's
    /// underlying scroll view, hence the introspection.)
    ///
    /// With `memory`, it also carries the table's scroll position across a rebuild of the table
    /// itself — a table re-created by `.id` (see `ContainersView.heightPattern`) otherwise opens
    /// scrolled to the top. The memory must live OUTSIDE the rebuilt subtree; this probe lives
    /// inside it, records every scroll, and restores the last one onto the new table.
    func suppressHorizontalScroller(keepingScrollIn memory: TableScrollMemory? = nil) -> some View {
        background(HorizontalScrollerSuppressor(memory: memory))
    }
}

/// A table's last scroll position, held across a rebuild of the table (see above).
@MainActor
final class TableScrollMemory {
    fileprivate var origin: NSPoint?
}

private struct HorizontalScrollerSuppressor: NSViewRepresentable {
    let memory: TableScrollMemory?

    func makeCoordinator() -> Coordinator { Coordinator(memory: memory) }

    func makeNSView(context: Context) -> NSView {
        let probe = NSView()
        // The AppKit table materializes a beat after this background lands — retry
        // on a short ladder. Pane switches recreate the view, re-running this.
        for delay: TimeInterval in [0, 0.25, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                [weak probe, coordinator = context.coordinator] in
                if let probe { coordinator.attach(around: probe) }
            }
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Holds the found scroll view and KEEPS the horizontal scroller off. A
    /// one-shot set isn't enough: SwiftUI re-asserts its scroller configuration
    /// when it updates the table — exactly when an inspector toggle resizes it —
    /// so re-apply on every frame change of the scroll view.
    @MainActor
    final class Coordinator {
        private weak var scrollView: NSScrollView?
        private let memory: TableScrollMemory?
        /// The position to restore once the table is mounted with content (`tryRestore`).
        /// One restore per table instance — no position, nothing pending.
        private var pendingOrigin: NSPoint?
        private var restored = false
        // nonisolated(unsafe): deinit is nonisolated and removeObserver is
        // thread-safe; the tokens are written once from the main actor.
        nonisolated(unsafe) private var observer: NSObjectProtocol?
        nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?

        init(memory: TableScrollMemory?) { self.memory = memory }

        func attach(around probe: NSView) {
            if let sv = scrollView {
                // Later ladder beats while already attached: the first chance at a
                // restore may have found no rows yet (rebuild raced the store) — retry.
                tryRestore(in: sv)
                return
            }
            guard let sv = Self.find(around: probe) else { return }
            scrollView = sv
            apply()
            sv.postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: sv, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
            guard let memory else { return }
            pendingOrigin = memory.origin
            tryRestore(in: sv)
            // Record every scroll — the clip view's bounds origin IS the scroll position.
            // Only while on screen: a table being torn down for a rebuild resets its clip
            // view, and that must not overwrite the position the new table restores.
            let clip = sv.contentView
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak clip, memory] _ in
                MainActor.assumeIsolated {
                    guard let clip, clip.window != nil else { return }
                    memory.origin = clip.bounds.origin
                }
            }
        }

        /// Scroll the rebuilt table back to where the old one was, clamped to its content.
        ///
        /// Never through `NSClipView.scroll(to:)`: that posts the bounds change, which
        /// synchronously drives `NSScrollView → NSTableView.prepareContentInRect` → row-view
        /// materialization into SwiftUI's `AppKitOutlineTableCoordinator` from this dispatch-
        /// timer slot. When the beat lands mid-row-update (a `.id(heightPattern)` rebuild is
        /// naturally correlated with container-list churn, and bursts follow a wake), the
        /// coordinator fetched a row item's subgraph mid-flux and AttributeGraph aborted —
        /// `AG::precondition_failure` in `outlineView(_:viewFor:item:)`, crash 8CECFFD2
        /// (v1.14.2). User scrolls are safe because AppKit event context never runs inside a
        /// SwiftUI transaction; a raw timer has no such guarantee, so the restore must not
        /// force content preparation at all. Move the origin un-posted (pure geometry —
        /// the bounds handler never runs), sync the scrollers, and let the next normal
        /// layout pass populate rows — the window-resize context the same machinery is
        /// proven in.
        private func tryRestore(in sv: NSScrollView) {
            guard !restored, let origin = pendingOrigin else { return }
            // Wait for a mounted table with real content: an unmounted view half-way
            // through teardown, or a rebuild that raced ahead of the store, would otherwise
            // get restore-gated to an empty origin — and poke SwiftUI mid-teardown.
            guard sv.window != nil,
                  let tv = sv.documentView as? NSTableView,
                  tv.numberOfRows > 0, tv.frame.height > 0 else { return }
            restored = true
            pendingOrigin = nil
            let clip = sv.contentView
            let maxY = max(tv.frame.height - clip.bounds.height, clip.bounds.origin.y)
            let target = NSPoint(x: clip.bounds.origin.x, y: min(origin.y, maxY))
            let wasPosting = clip.postsBoundsChangedNotifications
            clip.postsBoundsChangedNotifications = false
            clip.setBoundsOrigin(target)
            clip.postsBoundsChangedNotifications = wasPosting
            sv.reflectScrolledClipView(clip)
            tv.needsLayout = true
            // The un-posted origin change skipped the bounds observer — record the
            // clamped position ourselves, as that observer would have.
            memory?.origin = target
        }

        private func apply() {
            guard let sv = scrollView else { return }
            // Measured: SwiftUI does re-enable the scroller (the attach-time log
            // caught it re-asserting) — both checks must stay cheap and idempotent.
            if sv.hasHorizontalScroller { sv.hasHorizontalScroller = false }
            if sv.horizontalScrollElasticity != .none { sv.horizontalScrollElasticity = .none }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        }

        /// Climb from the probe until an ancestor's subtree contains a table scroll
        /// view, then stop — never wander up to the window, where we'd grab some
        /// OTHER component's scroll view (each table/list opts in with its own probe).
        private static func find(around probe: NSView) -> NSScrollView? {
            var node = probe.superview
            for _ in 0..<6 {
                guard let host = node else { return nil }
                if let found = tableScrollView(in: host) { return found }
                node = host.superview
            }
            return nil
        }

        private static func tableScrollView(in root: NSView, depth: Int = 0) -> NSScrollView? {
            if depth > 12 { return nil }
            if let scroll = root as? NSScrollView, scroll.documentView is NSTableView {
                return scroll
            }
            for sub in root.subviews {
                if let found = tableScrollView(in: sub, depth: depth + 1) { return found }
            }
            return nil
        }
    }
}

@MainActor
enum TableLayout {
    private static func key(_ name: String) -> String { "velox.tableLayout.v2.\(name)" }

    static func load<R: Identifiable>(_ name: String) -> TableColumnCustomization<R> {
        guard let data = UserDefaults.standard.data(forKey: key(name)),
              let value = try? JSONDecoder().decode(TableColumnCustomization<R>.self, from: data)
        else { return TableColumnCustomization<R>() }
        return value
    }

    static func save<R: Identifiable>(_ name: String, _ value: TableColumnCustomization<R>) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key(name))
    }
}

extension View {
    /// The tinted capsule every status badge wears (containers, machines, checkpoints).
    func statusCapsule(tint: Color) -> some View {
        font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }

    func persistTableLayout<R: Identifiable>(_ layout: TableColumnCustomization<R>,
                                             _ name: String) -> some View {
        onChange(of: layout) { _, newValue in TableLayout.save(name, newValue) }
    }

    /// Keeps a dashboard table's highlight equal to what its actions act on: every selection
    /// change is narrowed to `TableSelection.effective` (visible rows; a header un-highlights
    /// once its members are only partly picked). Every multi-select pane uses this together
    /// with `TableSelection.resolve` — one selection rule, never a per-pane variant.
    func honestSelection(_ selection: Binding<Set<String>>,
                         _ scope: @escaping () -> TableSelection) -> some View {
        onChange(of: selection.wrappedValue) { _, ids in
            let effective = scope().effective(ids)
            if effective != ids { selection.wrappedValue = effective }
        }
    }
}

/// A rounded content surface used for every dashboard tile. A hairline border
/// plus a whisper of shadow lifts it off the window background in both appearances.
struct DashboardCard<Content: View>: View {
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            .padding(Theme.cardPadding)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.06), radius: 1.5, y: 1)
    }
}

/// A single headline metric: an icon-tinted title, a large rounded value, and a
/// secondary caption. Used across the Overview grid.
struct StatCard: View {
    let title: String
    let systemImage: String
    let value: String
    var caption: String? = nil
    var tint: Color = .accentColor

    var body: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .font(.caption)
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(value)
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if let caption {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// A one-line strip pinned to a window edge: icon, message and its trailing actions (a fix,
/// then Dismiss), on the bar material with a divider where it meets the content.
struct BannerView<Action: View>: View {
    let text: String
    let systemImage: String
    var tint: Color? = nil
    /// The window edge the strip is pinned to; the divider goes on the opposite side.
    var edge: VerticalEdge = .top
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint ?? .primary)
            Text(text).lineLimit(2)
            Spacer(minLength: 8)
            action
        }
        .font(.callout)
        .padding(Theme.bannerPadding)
        .background(.bar)
        .overlay(alignment: edge == .top ? .bottom : .top) { Divider() }
    }
}
