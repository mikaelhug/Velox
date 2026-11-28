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
            Text("\(value) \(unit)")
                .monospacedDigit().frame(width: 92, alignment: .trailing)
        }
    }
}

/// "Changes apply after restart" banner with a Restart Engine button.
struct RestartBanner: View {
    @Environment(EngineController.self) private var engine
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("Changes apply after the engine restarts.")
            Spacer()
            Button("Restart Engine") { Task { await engine.restart() } }
                .disabled(engine.state.isBusy)
        }
    }
}
