import Foundation
import Observation

/// The prompt on screen, the text typed into it, and the error raised after it closed.
/// One instance per panel; the panel reaches it through `PromptPanel`.
@MainActor
@Observable
final class PromptState<Prompt: Equatable> {
    private(set) var prompt: Prompt?
    var text = ""
    var error: String?
    /// Failures of background work (`report`) that arrived while a prompt was up: shown once
    /// it closes, never over it — the prompt and its draft belong to the user.
    @ObservationIgnored private var held: [String] = []

    func show(_ prompt: Prompt, text: String = "") {
        self.prompt = prompt
        self.text = text
    }

    func clear() {
        prompt = nil
        text = ""
        guard !held.isEmpty else { return }
        let messages = held
        held = []
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: promptErrorPresentationDelay)
            for message in messages { self?.present(message) }
        }
    }

    /// Report a failure of work no prompt on screen started (a Duplicate, Move or Add Existing
    /// running in the background). Leaves an open prompt alone and shows the error after it.
    func report(_ message: String) {
        if prompt == nil { present(message) } else { held.append(message) }
    }

    /// Show `message`, beside an error already on screen rather than over it.
    func present(_ message: String) {
        guard let shown = error, shown != message else { error = message; return }
        error = shown + "\n" + message
    }
}

/// What every sidebar/table prompt panel shares (`WorkspacePanel`, `RemoteHostPanel`,
/// `MachinePanel`). A second alert can't be presented while the first is dismissing, and
/// every failure is raised from inside a dialog's own button — so `fail(_:)` dismisses
/// first and sets `error` on a later turn. Setting both at once loses the error silently.
@MainActor
protocol PromptPanel: AnyObject {
    associatedtype Prompt: Equatable
    var prompts: PromptState<Prompt> { get }
    /// Close the prompt. A panel with more to clear (drafts, a password) adds to it.
    func dismiss()
}

/// Delay before an error alert is presented, to let a dismissing prompt finish. Short
/// enough to feel immediate, long enough that the two don't collide.
let promptErrorPresentationDelay = Duration.milliseconds(150)

extension PromptPanel {
    var prompt: Prompt? { prompts.prompt }

    var text: String {
        get { prompts.text }
        set { prompts.text = newValue }
    }

    var error: String? {
        get { prompts.error }
        set { prompts.error = newValue }
    }

    func begin(_ prompt: Prompt, suggesting text: String = "") {
        prompts.show(prompt, text: text)
    }

    func dismiss() { prompts.clear() }

    /// Dismiss the current prompt and report a failure once it is off screen. Only for a
    /// failure the prompt on screen raised (from its own button); background work reports
    /// through `report(_:)`, which never closes a prompt it didn't open.
    func fail(_ message: String) {
        dismiss()
        Task { @MainActor [prompts] in
            try? await Task.sleep(for: promptErrorPresentationDelay)
            prompts.present(message)
        }
    }

    /// A background job's failure: shown now when no prompt is up, else once it closes. The
    /// prompt and any draft in it are left untouched.
    func report(_ message: String) { prompts.report(message) }
}
