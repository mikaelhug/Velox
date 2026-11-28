import Foundation
import Observation
import VeloxCore

/// Which workspace prompt is on screen, and the text the user has typed into it.
///
/// This lives outside the sidebar view on purpose, for two reasons that are easy to get
/// wrong and hard to notice:
///
/// 1. **The modals must not hang off a `Section`.** `WorkspacesSection`'s body *is* a
///    `Section` inside the sidebar `List`, and presentation modifiers attached to a section
///    are unreliable — the alert can simply never appear. Hoisting the state here lets
///    `RootView` attach them to the `List` itself, which is a stable host.
/// 2. **A failure surfaces only after its prompt has dismissed** (`PromptPanel.fail`) —
///    the case that matters here is a duplicate name or a delete the store refuses.
///
/// Keeping it as a plain observable object also makes the decisions — what the prompt says,
/// whether Delete is armed, what a confirmed action resolves to — testable without a UI.
@MainActor
@Observable
final class WorkspacePanel: PromptPanel {
    /// The prompt currently on screen. Exactly one at a time. (Presentation is driven by
    /// per-kind `isPresented` bindings in `WorkspacePrompts`, so no `Identifiable` needed.)
    enum Prompt: Equatable {
        case create
        case rename(Workspace)
        case duplicate(Workspace)
        case delete(Workspace)
        case confirmSwitch(Workspace)
    }

    /// `text` backs the field: the new name for create/rename/duplicate, the typed
    /// confirmation for delete.
    let prompts = PromptState<Prompt>()

    // MARK: - Decisions
    //
    // Pure, so the rules can be tested without presenting anything.

    /// The trimmed name a create/rename/duplicate would use, or nil when it isn't usable yet.
    var proposedName: String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Whether the typed confirmation matches the workspace being deleted. The rule itself
    /// lives on `Workspace` so it can be tested without a UI.
    var deleteConfirmed: Bool {
        guard case .delete(let workspace) = prompt else { return false }
        return workspace.deleteConfirmationMatches(text)
    }

    /// Whether the primary button of the current prompt should be enabled.
    var primaryEnabled: Bool {
        switch prompt {
        case .create, .rename, .duplicate: return proposedName != nil
        case .delete:                      return deleteConfirmed
        case .confirmSwitch:               return true
        case .none:                        return false
        }
    }
}
