import SwiftUI

/// A labeled integer slider (Settings Resources, VM editor).
struct IntSlider: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    let unit: String

    var body: some View {
        HStack {
            // `Slider(step:)` counts from the lower bound (a 64 GB step over 8… lands on 72,
            // 136, 200), so the setter also snaps to whole multiples of `step`.
            Slider(value: Binding(
                get: { Double(value) },
                set: { value = min(range.upperBound, max(range.lowerBound,
                                                         Int(($0 / Double(step)).rounded()) * step)) }),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: Double(step))
            Text(verbatim: "\(value) \(unit)")
                .monospacedDigit().frame(width: 92, alignment: .trailing)
        }
    }

    /// The disk-size step: coarse on a big volume, so a drag isn't 1 GB at a time.
    static func diskStep(upper: Int) -> Int { upper > 512 ? 64 : 8 }
}

/// Hints shared by the app and VM settings.
enum SettingsHint {
    static let nestedVirtualizationUnsupported = "Requires Apple M3 or later."
}

