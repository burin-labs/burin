//! The [`CommandContext`] trait — the seam between the engine-free command
//! handlers and the app that actually owns state, the Harn bridge, the
//! clipboard, etc.
//!
//! Handlers in [`crate::dispatch`] only ever touch this trait, so the whole
//! crate stays free of `burin-tui-engine` / harn. The app crate implements
//! `CommandContext` against its real stores and bridge; tests implement a
//! recording mock (see `dispatch::tests::MockContext`).
//!
//! The method grouping mirrors the capability clusters the Rust TUI needs:
//! overlay openers, mode/theme/config setters, ACP-method senders, and a handful
//! of app-side actions (login, voice, eval, scan, ...) that the trait delegates
//! so the app can wire them without pulling engine dependencies into this crate.
//! Methods the app has not wired yet should return [`CommandContext::not_wired`]
//! so the user sees a clear "not yet wired" notice instead of a panic.

use serde_json::Value;

/// Overlays / panels the TUI can open. One enum keeps overlay command dispatch
/// out of the app-specific state types while still making the opener seam
/// explicit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Overlay {
    /// `/changelog` — the changelog overlay.
    Changelog,
    /// `/timeline` — the session timeline forest.
    Timeline,
    /// `/subagents` — the subagents panel.
    Subagents,
    /// `/channels` — the channels panel.
    Channels,
    /// `/stats`, `/session info` — the session overview.
    SessionOverview,
    /// `/sessions`, `/chats`, `/history` — the saved-session picker.
    SessionsPicker,
    /// `/model` (no args) — the model picker.
    ModelPicker,
    /// `/prompts` — the saved-prompts surface.
    Prompts,
    /// `/skill-catalog` — the skill catalog browser.
    SkillCatalog,
    /// `/review` — the post-turn edit review pane.
    Review,
}

/// What a handler hands back. `Ok(Some(msg))` surfaces `msg` to the user;
/// `Ok(None)` is a silent success (e.g. an overlay opened with no notice);
/// `Err(msg)` is a user-facing error string. This matches the TS
/// `Promise<string | null>` plus the dispatcher's "Unknown command" error
/// path — the app renders both arms the same way.
pub type CommandResult = Result<Option<String>, String>;

/// The capability seam every slash-command handler is written against.
///
/// Implemented by the app (against real stores + bridge) and by test mocks.
/// Default method bodies route app-side-only capabilities through
/// [`CommandContext::not_wired`] so the crate compiles and tests pass before
/// the app finishes wiring each one; the app overrides the ones it has wired.
pub trait CommandContext {
    // ---- Overlays ---------------------------------------------------------

    /// Open an overlay / panel. Returns the optional notice to surface (the TS
    /// openers return `null`, so the default is `Ok(None)`).
    fn open_overlay(&mut self, overlay: Overlay) -> CommandResult {
        let _ = overlay;
        Ok(None)
    }

    // ---- Mode / theme / config setters ------------------------------------

    /// Set the agent mode (`agent` | `plan` | `ask` | `architect`).
    fn set_mode(&mut self, mode: &str) -> CommandResult;

    /// Set the UI theme (`auto` | `dark` | `light`).
    fn set_theme(&mut self, theme: &str) -> CommandResult;

    /// Set the conversation language by code or name.
    fn set_language(&mut self, code: &str) -> CommandResult {
        self.not_wired("/language", code)
    }

    /// Set the tool-approval policy (`auto` | `prompt` | `prompt-writes`).
    fn set_tool_approval(&mut self, policy: &str) -> CommandResult {
        self.not_wired("/approve", policy)
    }

    /// Set the filesystem apply mode (`live` | `staged`).
    fn set_apply_mode(&mut self, mode: &str) -> CommandResult {
        self.not_wired("/apply-mode", mode)
    }

    /// Configure or operate the Git checkpoint safety net.
    fn checkpoint_action(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/checkpoint", "")
    }

    /// Toggle a named boolean surface flag. The `flag` is the canonical surface
    /// name; `state` is `Some(true/false)` for an explicit set or `None` to
    /// flip.
    fn toggle(&mut self, flag: &str, state: Option<bool>) -> CommandResult {
        let _ = state;
        self.not_wired("toggle", flag)
    }

    /// Show or set the screen-reader layout mode (`on` | `off` | `auto`).
    fn set_accessibility_mode(&mut self, mode: Option<&str>) -> CommandResult {
        let detail = mode.unwrap_or("");
        self.not_wired("/accessibility", detail)
    }

    /// Show or set mouse capture (`on` | `off`). Off hands drag-select back to
    /// the terminal.
    fn set_mouse_capture(&mut self, mode: Option<&str>) -> CommandResult {
        let detail = mode.unwrap_or("");
        self.not_wired("/mouse", detail)
    }

    /// `/retention [keep <days|forever> | sweep | clear [confirm]]`: show or
    /// change how long this project's local session history is kept, apply the
    /// window now, or clear the whole record.
    fn history_retention_action(&mut self, args: &[String]) -> CommandResult {
        self.not_wired("/retention", &args.join(" "))
    }

    // ---- Turn state query -------------------------------------------------

    /// True iff a turn is in flight (a prompt is outstanding or parked before
    /// delivery). The dispatcher consults this with the catalog's dispatch
    /// class to defer conversation
    /// mutations until a prompt reaches a terminal render event. The default is
    /// `false` so engine-free contexts (and the routing mock) never defer.
    fn turn_in_flight(&self) -> bool {
        false
    }

    /// Queue a command whose declared policy requires the current turn to end.
    /// The dispatcher owns the decision; the app owns the durable next-turn
    /// intent and renders its confirmation.
    fn defer_conversation_command(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(
            command,
            burin_tui_util::localization::translate("turn-boundary queue"),
        )
    }

    // ---- ACP-method senders -----------------------------------------------

    /// Send a raw ACP request through the bridge. `method` is one of the
    /// `burin_tui_protocol::method::*` constants used purely for the wire — it is
    /// internal jargon and must never reach the user. `notice` is the
    /// caller-authored, plain-language confirmation to surface (or `None` for a
    /// silent send); the app surfaces `notice` and nothing else, so the wire
    /// method name can never leak into a timeline notice (bc#4839). The default
    /// reports the lack of a wired bridge.
    fn send_acp(&mut self, method: &str, params: Value, notice: Option<&str>) -> CommandResult {
        let _ = (params, notice);
        self.not_wired("ACP", method)
    }

    /// Fork only from a history position acknowledged by the runtime.
    fn fork_session(&mut self, beginning: bool, title: &str) -> CommandResult {
        let _ = (beginning, title);
        self.not_wired("fork", "")
    }

    // ---- Conversation control ---------------------------------------------

    /// Submit `text` as a prompt turn (used by handlers that fall through to a
    /// prompt, e.g. `/plan <task>`).
    fn submit_prompt(&mut self, text: &str) -> CommandResult {
        self.not_wired("submit", text)
    }

    /// Clear the current conversation.
    fn clear_conversation(&mut self) -> CommandResult;

    /// Cancel the running turn or pending prompt.
    fn cancel(&mut self) -> CommandResult;

    /// Quit the TUI. Implementations typically signal an exit and never
    /// return a normal notice; the dispatcher treats the returned result the
    /// same as any other.
    fn quit(&mut self) -> CommandResult;

    // ---- Reports / read-only surfaces -------------------------------------

    /// Render the session cost report.
    fn cost_report(&mut self) -> CommandResult;

    /// Set or show the per-session spend limit (burin#1480). `args` is the
    /// remaining tokens after `/limit`: empty shows the current cap, `off`
    /// clears it, a bare number or `$N` sets a USD cap, and `Ntok` (e.g.
    /// `50000tok`) sets a token cap. The cap is single-sourced on harn's
    /// `call_budget` primitive — the client only stores it for the HUD + the
    /// engine-install seed. The default body keeps it honest until wired.
    fn set_spend_limit(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/limit", "")
    }

    /// Render `/help`, optionally focused by the remaining command arguments.
    fn help(&mut self, args: &[String]) -> CommandResult;

    /// Surface an informational notice without any other side effect. Returns
    /// the message wrapped so the dispatcher can forward it. Handlers use this
    /// for purely textual responses.
    fn notice(&mut self, message: &str) -> CommandResult {
        Ok(Some(message.to_string()))
    }

    // ---- App-side-only delegated capabilities -----------------------------
    //
    // These need engine/app work the trait can't express directly. The app
    // implements them; until then `not_wired` keeps the surface honest.

    /// Credentials: keys, secrets, variables. `action` is
    /// the canonical command word (e.g. `/keys`); `args` is the remaining
    /// argument text.
    fn account_action(&mut self, action: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(action, "")
    }

    /// Run a headless / subprocess-backed command (eval, scan, monitor-pr,
    /// env, library, persona, merge-captain, workflow, context, portal,
    /// import-pack, analyze-feedback, usage, ollama, llama-server, …).
    /// `command` is the canonical command word; `args` the rest.
    fn run_app_command(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Memory / skills store actions (`/memory`, `/skill`, `/skills`,
    /// `/learn`, `/harn-skills`).
    fn memory_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Tool-call surface actions (`/copy`, `/expand`, `/peek`, `/restore`,
    /// `/debug`, `/show-paste`). `command` is the canonical word; `args` the
    /// rest.
    fn tool_call_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Post-turn edit review actions (`/review apply`, `/review clear`).
    fn review_action(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/review", "")
    }

    /// Local Agents API attach actions (`/attach`).
    fn attach_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Messages this session sent that the agent has not read yet
    /// (`/pending`, `/withdraw`, `/replace`).
    fn pending_prompt_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Anchor / workspace-root actions (`/roots`, `/add-root`, `/reanchor`,
    /// `/fork-to-new-session`).
    fn anchor_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Feedback-history actions (`/good`, `/bad`, `/feedback`). `rating` is
    /// `Some("good"/"bad")` for the rating commands.
    fn feedback_action(
        &mut self,
        command: &str,
        rating: Option<&str>,
        args: &[String],
    ) -> CommandResult {
        let _ = (rating, args);
        self.not_wired(command, "")
    }

    /// Voice transcription input (`/voice`).
    fn voice_action(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/voice", "")
    }

    /// Permissions / approvals read-only surfaces (`/permissions`,
    /// `/approvals`).
    fn permissions_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Workspace trust (`/trust`): the escape hatch from a read-only session.
    fn trust_action(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/trust", "")
    }

    /// Consequential-action safety, history, and spend (`/safety`, `/activity`,
    /// `/spend`). History is independent from model token-cost reporting.
    fn external_actions_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Protected personal facts used only for purpose-bound external actions.
    fn protected_profile_action(&mut self, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired("/personal-details", "")
    }

    /// MCP / connected-service / LSP surfaces (`/mcp`, `/services`, `/lsp`).
    fn integrations_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Plan execution and staged-FS apply / discard (`/apply`, `/discard-staged`).
    fn apply_command_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let _ = args;
        self.not_wired(command, "")
    }

    /// Restart the Harn supervisor (`/restart-harn`).
    fn restart_harn(&mut self) -> CommandResult {
        self.not_wired("/restart-harn", "")
    }

    // ---- "not yet wired" helper -------------------------------------------

    /// Standard "not yet wired" notice. The app overrides the capability
    /// methods above one at a time; everything still routed here returns a
    /// uniform, user-legible message rather than panicking. `surface` is the
    /// command/capability; `detail` is optional extra context.
    fn not_wired(&mut self, surface: &str, detail: &str) -> CommandResult {
        let suffix = if detail.is_empty() {
            String::new()
        } else {
            format!(" ({detail})")
        };
        Ok(Some(burin_tui_util::localized_format!(
            "{surface}{suffix} is not yet wired in the Rust TUI.",
            suffix = suffix,
            surface = surface
        )))
    }
}
