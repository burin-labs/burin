//! The dispatcher — routes a [`ParsedCommand`](crate::parse::ParsedCommand)
//! to the right [`CommandContext`] method.
//!
//! Resolves the (possibly-aliased) command word, then runs its handler against
//! the context. Unknown commands return a user-facing
//! `Unknown command: ... Use /help ...` error.
//!
//! "Fully wired" commands resolve entirely through the trait's first-class
//! methods (mode/theme/clear/cancel/quit/help/cost/overlay-openers and the
//! ACP-method senders). "Context-delegated" commands route to a clearly-named
//! delegating method (`account_action`, `run_app_command`, …) that the app
//! fills in; until then those return the `not_wired` notice. See the crate
//! README/report for the per-command split.

use serde_json::json;

use burin_tui_protocol::method;

use crate::context::{CommandContext, CommandResult, Overlay};
use crate::parse::ParsedCommand;
use crate::registry;

/// Dispatch a parsed command against the context. Resolves aliases to the
/// canonical name first, then routes. Returns the handler's
/// [`CommandResult`], or an `Err` for an unknown command.
pub fn dispatch(ctx: &mut impl CommandContext, parsed: &ParsedCommand) -> CommandResult {
    dispatch_with_flags(ctx, parsed, &burin_feature_flags::FeatureFlags::new())
}

/// Canonical dispatch with an already-resolved host flag reader.
pub fn dispatch_with_flags(
    ctx: &mut impl CommandContext,
    parsed: &ParsedCommand,
    flags: &burin_feature_flags::FeatureFlags,
) -> CommandResult {
    let Some(command) = registry::lookup_with(&parsed.name, flags) else {
        return Err(burin_tui_util::localized_format!(
            "Unknown command: {}. Use /help for available commands.",
            parsed.name
        ));
    };
    let canonical = command.name;
    let args = &parsed.args;
    let first = parsed.first_arg();
    if command.dispatch_class().defers_while_turn_in_flight() && ctx.turn_in_flight() {
        return ctx.defer_conversation_command(canonical, args);
    }
    match canonical {
        // ---- Fully wired: mode / theme / config -------------------------
        "/mode" => match first {
            Some(mode) => ctx.set_mode(mode),
            None => ctx.notice(burin_tui_util::localization::translate(
                "Usage: /mode <agent|plan|ask|architect>",
            )),
        },
        "/agent" => ctx.set_mode("agent"),
        "/architect" => ctx.set_mode("architect"),
        "/ask" => ctx.set_mode("ask"),
        "/plan" => {
            let rest = parsed.args_joined();
            if rest.is_empty() {
                ctx.set_mode("plan")
            } else {
                ctx.run_app_command("/plan", args)
            }
        }
        "/theme" => match first {
            Some(theme) => ctx.set_theme(theme),
            None => ctx.notice(burin_tui_util::localization::translate(
                "Usage: /theme <auto|dark|light>",
            )),
        },
        "/language" => ctx.set_language(&parsed.args_joined()),
        // The whole argument string, not just the first word: `/approve` takes
        // a rung plus an optional `--session` scope (bc#8752), and passing the
        // head alone silently dropped the scope.
        "/approve" => {
            let rest = parsed.args_joined();
            ctx.set_tool_approval(if rest.is_empty() { "status" } else { &rest })
        }
        "/apply-mode" => match first {
            Some(mode) => ctx.set_apply_mode(mode),
            None => ctx.notice(burin_tui_util::localization::translate(
                "Usage: /apply-mode <live|staged>",
            )),
        },
        "/checkpoint" => ctx.checkpoint_action(args),
        "/verbose" => ctx.toggle("verbose", parse_on_off(first)),
        "/debug" => ctx.tool_call_action("/debug", args),
        "/skills" => ctx.memory_action("/skills", args),
        "/accessibility" => ctx.set_accessibility_mode(first),
        "/mouse" => ctx.set_mouse_capture(first),
        "/retention" => ctx.history_retention_action(args),

        // ---- Fully wired: conversation control --------------------------
        "/clear" => ctx.clear_conversation(),
        "/cancel" => ctx.cancel(),
        "/quit" => ctx.quit(),
        "/cost" => ctx.cost_report(),
        "/limit" => ctx.set_spend_limit(args),
        "/help" => ctx.help(args),

        // ---- Fully wired: overlay openers -------------------------------
        "/changelog" => ctx.open_overlay(Overlay::Changelog),
        "/timeline" => ctx.open_overlay(Overlay::Timeline),
        "/subagents" if args.is_empty() => ctx.open_overlay(Overlay::Subagents),
        "/subagents" => ctx.run_app_command("/subagents", args),
        "/channels" => ctx.open_overlay(Overlay::Channels),
        "/stats" => ctx.open_overlay(Overlay::SessionOverview),
        "/sessions" => ctx.open_overlay(Overlay::SessionsPicker),
        "/prompts" => ctx.open_overlay(Overlay::Prompts),
        "/skill-catalog" => ctx.open_overlay(Overlay::SkillCatalog),
        "/review" if args.is_empty() => ctx.open_overlay(Overlay::Review),
        "/review" => ctx.review_action(args),

        // ---- Fully wired: ACP-method senders ----------------------------
        "/fork" => {
            let title = parsed.args_joined();
            ctx.fork_session(false, &title)
        }
        "/side" => {
            let (keep_first, title) = parse_side_args(args);
            if keep_first.is_some_and(|count| count > 0) {
                return Err(burin_tui_util::localization::translate("Selected-message forks are unavailable because this conversation does not expose canonical message identities. Use /fork for the current history or /side 0 for the beginning.").to_string());
            }
            ctx.fork_session(keep_first == Some(0), &title)
        }
        "/compact" => {
            let instructions = parsed.args_joined();
            ctx.send_acp(
                method::SESSION_SET_CONFIG_OPTION,
                json!({ "configId": "compact", "instructions": instructions }),
                Some(burin_tui_util::localization::translate(
                    "Compaction will apply on the next turn.",
                )),
            )
        }

        // ---- Context-delegated: messages waiting for the agent ----------
        "/pending" | "/withdraw" | "/replace" => ctx.pending_prompt_action(canonical, args),

        // ---- Context-delegated: credentials and session inputs ----------
        "/keys" | "/secrets" | "/variables" => ctx.account_action(canonical, args),

        // ---- Context-delegated: memory / skills -------------------------
        "/memory" | "/checks" | "/skill" | "/learn" | "/harn-skills" => {
            ctx.memory_action(canonical, args)
        }

        // ---- Context-delegated: tool-call surfaces ----------------------
        "/copy" | "/expand" | "/peek" | "/restore" | "/retry" | "/rewind" | "/show-paste" => {
            ctx.tool_call_action(canonical, args)
        }

        // ---- Context-delegated: feedback history ------------------------
        "/good" => ctx.feedback_action(canonical, Some("good"), args),
        "/bad" => ctx.feedback_action(canonical, Some("bad"), args),
        "/feedback" => ctx.feedback_action(canonical, None, args),

        // ---- Context-delegated: attach ----------------------------------
        "/attach" => ctx.attach_action(canonical, args),

        // ---- Context-delegated: image attachment (#3219) ----------------
        "/image" => ctx.run_app_command("/image", args),

        // ---- Context-delegated: anchors ---------------------------------
        "/roots" | "/add-root" | "/reanchor" | "/fork-to-new-session" => {
            ctx.anchor_action(canonical, args)
        }

        // ---- Context-delegated: apply / staged FS ----------------------
        "/apply" | "/discard-staged" => ctx.apply_command_action(canonical, args),

        // ---- Context-delegated: permissions / approvals -----------------
        "/permissions" | "/approvals" | "/sandbox" => ctx.permissions_action(canonical, args),

        // ---- Context-delegated: workspace trust -------------------------
        "/trust" => ctx.trust_action(args),

        // ---- Context-delegated: external action ledger ------------------
        "/activity" | "/spend" | "/safety" => ctx.external_actions_action(canonical, args),

        // ---- Context-delegated: protected personal profile -------------
        "/personal-details" => ctx.protected_profile_action(args),

        // ---- Context-delegated: integrations ----------------------------
        "/mcp" | "/services" | "/lsp" => ctx.integrations_action(canonical, args),

        // ---- Context-delegated: voice -----------------------------------
        "/voice" => ctx.voice_action(args),

        // ---- Context-delegated: Harn supervisor -------------------------
        "/restart-harn" => ctx.restart_harn(),

        // ---- Context-delegated: model picker / settings -----------------
        // Both forms (no-arg picker open, and direct selector/settings) route to
        // the app's model handler so its turn-active guard applies uniformly: a
        // mid-stream switch (or opening the picker to switch) must be rejected
        // since it would re-pin the session model + re-budget compaction in
        // flight. The handler opens the picker itself when args are empty.
        "/model" => ctx.run_app_command("/model", args),
        "/setup" => ctx.run_app_command("/setup", args),

        // ---- Context-delegated: headless / subprocess-backed ------------
        "/portal" | "/notify" | "/lane" | "/gui" | "/usage" | "/analyze-feedback" | "/guard"
        | "/ollama" | "/llama-server" | "/workflow" | "/context" | "/context-profile"
        | "/flags" | "/computer" | "/library" | "/workflows" | "/persona" | "/merge-captain"
        | "/scan" | "/worktree-prune" | "/env" | "/eval" | "/monitor-pr" | "/inbox"
        | "/session" | "/rename" | "/goal" | "/import-pack" | "/run" | "/doctor" | "/settings"
        | "/report" => ctx.run_app_command(canonical, args),

        // The registry and this match are kept in lockstep by tests; an
        // unrouted-but-registered command is a bug, so surface it loudly
        // rather than silently no-op.
        other => Err(burin_tui_util::localized_format!(
            "Command {other} is registered but has no dispatch route — this is a bug.",
            other = other
        )),
    }
}

/// Parse the optional legacy display count without treating it as a history position.
fn parse_side_args(args: &[String]) -> (Option<u64>, String) {
    match args.split_first() {
        Some((head, tail)) => match head.parse::<u64>() {
            Ok(n) => (Some(n), tail.join(" ")),
            Err(_) => (None, args.join(" ")),
        },
        None => (None, String::new()),
    }
}

/// Map an optional `on`/`off`/`enable`/`disable` token to an explicit toggle
/// state; anything else (including `None`) means "flip".
fn parse_on_off(arg: Option<&str>) -> Option<bool> {
    match arg.map(str::to_ascii_lowercase).as_deref() {
        Some("on" | "enable") => Some(true),
        Some("off" | "disable") => Some(false),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context::{CommandContext, CommandResult, Overlay};
    use crate::parse::parse;
    use crate::registry::COMMANDS;
    use serde_json::Value;

    /// A recording mock: every trait method appends a `(method, detail)` row
    /// to `calls` so tests can assert routing. Returns benign success values.
    #[derive(Default)]
    struct MockContext {
        calls: Vec<(String, String)>,
        /// When set, `turn_in_flight()` reports a prompt outstanding so the
        /// dispatcher's session-mutating guards (`/compact`, `/fork`, `/side`) defer.
        turn_in_flight: bool,
    }

    impl MockContext {
        fn record(&mut self, method: &str, detail: impl Into<String>) -> CommandResult {
            self.calls.push((method.to_string(), detail.into()));
            Ok(None)
        }

        /// The recorded method names, in order.
        fn methods(&self) -> Vec<&str> {
            self.calls.iter().map(|(m, _)| m.as_str()).collect()
        }

        fn last(&self) -> &(String, String) {
            self.calls.last().expect("a recorded call")
        }
    }

    impl CommandContext for MockContext {
        fn turn_in_flight(&self) -> bool {
            self.turn_in_flight
        }
        fn defer_conversation_command(&mut self, command: &str, args: &[String]) -> CommandResult {
            self.record(
                "defer_conversation_command",
                format!("{command}:{}", args.join(" ")),
            )
        }
        fn open_overlay(&mut self, overlay: Overlay) -> CommandResult {
            self.record("open_overlay", format!("{overlay:?}"))
        }
        fn set_mode(&mut self, mode: &str) -> CommandResult {
            self.record("set_mode", mode)
        }
        fn set_theme(&mut self, theme: &str) -> CommandResult {
            self.record("set_theme", theme)
        }
        fn set_language(&mut self, code: &str) -> CommandResult {
            self.record("set_language", code)
        }
        fn set_tool_approval(&mut self, policy: &str) -> CommandResult {
            self.record("set_tool_approval", policy)
        }
        fn set_apply_mode(&mut self, mode: &str) -> CommandResult {
            self.record("set_apply_mode", mode)
        }
        fn checkpoint_action(&mut self, args: &[String]) -> CommandResult {
            self.record("checkpoint_action", args.join(" "))
        }
        fn toggle(&mut self, flag: &str, state: Option<bool>) -> CommandResult {
            self.record("toggle", format!("{flag}:{state:?}"))
        }
        fn set_accessibility_mode(&mut self, mode: Option<&str>) -> CommandResult {
            self.record("set_accessibility_mode", mode.unwrap_or(""))
        }
        fn set_mouse_capture(&mut self, mode: Option<&str>) -> CommandResult {
            self.record("set_mouse_capture", mode.unwrap_or(""))
        }
        fn history_retention_action(&mut self, args: &[String]) -> CommandResult {
            self.record("history_retention_action", args.join(" "))
        }
        fn send_acp(&mut self, method: &str, params: Value, notice: Option<&str>) -> CommandResult {
            // Record the wire call for routing assertions, then return the
            // caller's plain-language notice exactly as the real app does — so
            // notice assertions exercise the true user-visible string.
            self.calls
                .push(("send_acp".to_string(), format!("{method}:{params}")));
            Ok(notice.map(str::to_string))
        }
        fn fork_session(&mut self, beginning: bool, title: &str) -> CommandResult {
            self.calls
                .push(("fork_session".to_string(), format!("{beginning}:{title}")));
            Ok(Some(
                "Reading acknowledged conversation history before forking.".to_string(),
            ))
        }
        fn submit_prompt(&mut self, text: &str) -> CommandResult {
            self.record("submit_prompt", text)
        }
        fn clear_conversation(&mut self) -> CommandResult {
            self.record("clear_conversation", "")
        }
        fn cancel(&mut self) -> CommandResult {
            self.record("cancel", "")
        }
        fn quit(&mut self) -> CommandResult {
            self.record("quit", "")
        }
        fn cost_report(&mut self) -> CommandResult {
            self.record("cost_report", "")
        }
        fn set_spend_limit(&mut self, args: &[String]) -> CommandResult {
            self.record("set_spend_limit", args.join(" "))
        }
        fn help(&mut self, args: &[String]) -> CommandResult {
            self.record("help", args.join(" "))
        }
        fn notice(&mut self, message: &str) -> CommandResult {
            self.record("notice", message)
        }
        fn account_action(&mut self, action: &str, _args: &[String]) -> CommandResult {
            self.record("account_action", action)
        }
        fn run_app_command(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("run_app_command", command)
        }
        fn memory_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("memory_action", command)
        }
        fn tool_call_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("tool_call_action", command)
        }
        fn review_action(&mut self, args: &[String]) -> CommandResult {
            self.record("review_action", args.join(" "))
        }
        fn attach_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("attach_action", command)
        }
        fn pending_prompt_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("pending_prompt_action", command)
        }
        fn anchor_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("anchor_action", command)
        }
        fn feedback_action(
            &mut self,
            command: &str,
            rating: Option<&str>,
            _args: &[String],
        ) -> CommandResult {
            self.record("feedback_action", format!("{command}:{rating:?}"))
        }
        fn voice_action(&mut self, _args: &[String]) -> CommandResult {
            self.record("voice_action", "")
        }
        fn permissions_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("permissions_action", command)
        }
        fn trust_action(&mut self, _args: &[String]) -> CommandResult {
            self.record("trust_action", "")
        }
        fn external_actions_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("external_actions_action", command)
        }
        fn protected_profile_action(&mut self, _args: &[String]) -> CommandResult {
            self.record("protected_profile_action", "")
        }
        fn integrations_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("integrations_action", command)
        }
        fn apply_command_action(&mut self, command: &str, _args: &[String]) -> CommandResult {
            self.record("apply_command_action", command)
        }
        fn restart_harn(&mut self) -> CommandResult {
            self.record("restart_harn", "")
        }
    }

    fn run(input: &str) -> (MockContext, CommandResult) {
        let mut ctx = MockContext::default();
        let parsed = parse(input).expect("a slash command");
        let result = dispatch_with_flags(&mut ctx, &parsed, &launch_flags(true));
        (ctx, result)
    }

    /// Dispatch `input` against a context that reports a turn in flight.
    fn run_busy(input: &str) -> (MockContext, CommandResult) {
        let mut ctx = MockContext {
            turn_in_flight: true,
            ..Default::default()
        };
        let parsed = parse(input).expect("a slash command");
        let result = dispatch_with_flags(&mut ctx, &parsed, &launch_flags(true));
        (ctx, result)
    }

    fn launch_flags(enabled: bool) -> burin_feature_flags::FeatureFlags {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let overlay = burin_feature_flags::LaunchSurface::ALL
            .iter()
            .map(|surface| (surface.flag_key(), enabled))
            .collect::<std::collections::BTreeMap<_, _>>();
        std::fs::write(
            root.join("flags.local.json"),
            serde_json::to_vec(&overlay).unwrap(),
        )
        .unwrap();
        burin_feature_flags::FeatureFlags::with_paths(
            root.join("flags.json"),
            root.join("flags.local.json"),
        )
    }

    #[test]
    fn launch_visibility_refuses_invocation_and_restores_dogfood_handlers() {
        let off = launch_flags(false);
        let on = launch_flags(true);
        for name in ["/portal", "/merge-captain", "/flags"] {
            let parsed = parse(name).unwrap();
            let mut refused = MockContext::default();
            assert!(
                dispatch_with_flags(&mut refused, &parsed, &off).is_err(),
                "{name}"
            );
            assert!(refused.calls.is_empty(), "hidden command fired: {name}");
            assert!(registry::lookup_with(name, &off).is_none());
            assert!(!registry::visible_commands_with(&off)
                .iter()
                .any(|command| command.name == name));
            let mut accepted = MockContext::default();
            assert!(
                dispatch_with_flags(&mut accepted, &parsed, &on).is_ok(),
                "{name}"
            );
            assert!(
                !accepted.calls.is_empty(),
                "enabled command did not fire: {name}"
            );
            assert!(registry::lookup_with(name, &on).is_some());
        }
    }

    /// Assert the single recorded method for `input` is `method`.
    fn assert_routes(input: &str, method: &str) {
        let (ctx, result) = run(input);
        assert!(result.is_ok(), "{input} errored: {result:?}");
        assert_eq!(ctx.methods(), vec![method], "{input} routed wrong");
    }

    #[test]
    fn unknown_command_errors() {
        let mut ctx = MockContext::default();
        let parsed = parse("/nope").expect("parsed");
        let err = dispatch(&mut ctx, &parsed).expect_err("unknown should err");
        assert!(err.contains("Unknown command: /nope"));
        assert!(ctx.calls.is_empty());
    }

    // ---- ~25 representative routing assertions --------------------------

    #[test]
    fn mode_family_routes_to_set_mode() {
        assert_routes("/mode plan", "set_mode");
        assert_routes("/agent", "set_mode");
        assert_routes("/architect", "set_mode");
        assert_routes("/ask", "set_mode");
        assert_eq!(run("/mode plan").0.last().1, "plan");
        assert_eq!(run("/agent").0.last().1, "agent");
    }

    #[test]
    fn theme_routes_to_set_theme() {
        assert_routes("/theme dark", "set_theme");
        assert_eq!(run("/theme dark").0.last().1, "dark");
    }

    #[test]
    fn theme_without_arg_is_a_notice() {
        assert_routes("/theme", "notice");
    }

    #[test]
    fn language_routes_to_set_language() {
        assert_routes("/language fr", "set_language");
    }

    #[test]
    fn approve_routes_to_set_tool_approval() {
        assert_routes("/approve auto", "set_tool_approval");
        assert_eq!(run("/approve auto").0.last().1, "auto");
        // The scope flag has to survive the hop. Passing only the first word
        // dropped it silently, so `--session` wrote the standing choice
        // anyway (bc#8752).
        assert_eq!(
            run("/approve auto-review --session").0.last().1,
            "auto-review --session"
        );
        assert_eq!(run("/approve").0.last().1, "status");
    }

    #[test]
    fn apply_mode_routes_to_set_apply_mode() {
        assert_routes("/apply-mode staged", "set_apply_mode");
    }

    #[test]
    fn checkpoint_routes_to_checkpoint_action() {
        assert_routes("/checkpoint on", "checkpoint_action");
        assert_eq!(run("/checkpoint revert abc123").0.last().1, "revert abc123");
    }

    #[test]
    fn verbose_and_aliases_route_to_toggle() {
        assert_routes("/verbose on", "toggle");
        assert_eq!(run("/verbose on").0.last().1, "verbose:Some(true)");
        // `/v` alias.
        assert_routes("/v off", "toggle");
        assert_eq!(run("/v off").0.last().1, "verbose:Some(false)");
        // No arg flips.
        assert_eq!(run("/verbose").0.last().1, "verbose:None");
    }

    #[test]
    fn accessibility_routes_to_accessibility_mode() {
        assert_routes("/accessibility", "set_accessibility_mode");
        assert_eq!(run("/accessibility").0.last().1, "");
        assert_routes("/accessibility auto", "set_accessibility_mode");
        assert_eq!(run("/accessibility auto").0.last().1, "auto");
    }

    #[test]
    fn mouse_routes_to_mouse_capture() {
        assert_routes("/mouse", "set_mouse_capture");
        assert_eq!(run("/mouse").0.last().1, "");
        assert_routes("/mouse off", "set_mouse_capture");
        assert_eq!(run("/mouse off").0.last().1, "off");
    }

    #[test]
    fn retention_and_its_forget_alias_route_with_their_arguments() {
        assert_routes("/retention", "history_retention_action");
        assert_eq!(run("/retention").0.last().1, "");
        assert_routes("/retention keep 7", "history_retention_action");
        assert_eq!(run("/retention keep 7").0.last().1, "keep 7");
        assert_routes("/forget clear confirm", "history_retention_action");
        assert_eq!(run("/forget clear confirm").0.last().1, "clear confirm");
    }

    #[test]
    fn clear_cancel_quit_cost_help_are_fully_wired() {
        assert_routes("/clear", "clear_conversation");
        // `/new` and `/reset` are "start fresh" aliases for `/clear`.
        assert_routes("/new", "clear_conversation");
        assert_routes("/reset", "clear_conversation");
        assert_routes("/cancel", "cancel");
        assert_routes("/quit", "quit");
        assert_routes("/exit", "quit"); // alias
        assert_routes("/cost", "cost_report");
        assert_routes("/help", "help");
        assert_routes("/help runtime", "help");
        assert_eq!(run("/help runtime").0.last().1, "runtime");
    }

    #[test]
    fn limit_routes_to_set_spend_limit() {
        assert_routes("/limit", "set_spend_limit");
        assert_routes("/spend-limit", "set_spend_limit"); // alias
        assert_routes("/limit $2.50", "set_spend_limit");
        assert_eq!(run("/limit $2.50").0.last().1, "$2.50");
        assert_eq!(run("/limit off").0.last().1, "off");
    }

    #[test]
    fn overlay_openers_route_to_open_overlay() {
        let cases = [
            ("/changelog", "Changelog"),
            ("/timeline", "Timeline"),
            ("/subagents", "Subagents"),
            ("/channels", "Channels"),
            ("/stats", "SessionOverview"),
            ("/sessions", "SessionsPicker"),
            ("/chats", "SessionsPicker"),
            ("/prompts", "Prompts"),
            ("/skill-catalog", "SkillCatalog"),
            ("/review", "Review"),
        ];
        for (input, expected_overlay) in cases {
            assert_routes(input, "open_overlay");
            assert_eq!(run(input).0.last().1, expected_overlay, "{input}");
        }
        assert_routes("/subagents refresh", "run_app_command");
    }

    #[test]
    fn fork_sends_session_fork() {
        let (ctx, result) = run("/fork my branch");
        assert!(result.is_ok());
        let (method_name, detail) = ctx.last();
        assert_eq!(method_name, "fork_session");
        assert_eq!(detail, "false:my branch");
    }

    #[test]
    fn side_parses_turn_count_and_title() {
        let (ctx, result) = run("/side 5 a title");
        assert!(result.unwrap_err().contains("canonical message identities"));
        assert!(ctx.calls.is_empty());
        assert_eq!(run("/side 0 a title").0.last().1, "true:a title");

        // Non-numeric first token => no keepFirst, whole tail is title.
        let (ctx2, _) = run("/side explore later");
        let (_, detail2) = ctx2.last();
        assert_eq!(detail2, "false:explore later");
    }

    #[test]
    fn pending_prompt_family_routes_to_its_owner() {
        for input in ["/pending", "/withdraw latest", "/replace latest new text"] {
            assert_routes(input, "pending_prompt_action");
        }
    }

    #[test]
    fn compact_sends_set_config_option() {
        let (ctx, _) = run("/compact be terse");
        let (method_name, detail) = ctx.last();
        assert_eq!(method_name, "send_acp");
        assert!(detail.starts_with("session/set_config_option:"));
        assert!(detail.contains("\"instructions\":\"be terse\""));
    }

    /// The catalog owns the in-flight-turn rule. Every conversation-mutating
    /// command defers through one context method; every other class continues
    /// to dispatch immediately. This prevents individual handlers from growing
    /// inconsistent turn guards as the registry expands.
    #[test]
    fn dispatch_class_is_the_only_in_flight_turn_gate() {
        for command in COMMANDS {
            let (ctx, result) = run_busy(command.name);
            assert!(
                result.is_ok(),
                "{} did not dispatch: {result:?}",
                command.name
            );
            let deferred = ctx.methods() == vec!["defer_conversation_command"];
            assert_eq!(
                deferred,
                command.dispatch_class().defers_while_turn_in_flight(),
                "{} has inconsistent active-turn routing",
                command.name
            );
        }
    }

    #[test]
    fn conversation_mutations_defer_the_canonical_command_and_arguments() {
        let (ctx, result) = run_busy("/side 3 wip");
        assert!(result.is_ok(), "/side should defer: {result:?}");
        assert_eq!(ctx.methods(), vec!["defer_conversation_command"]);
        assert_eq!(ctx.last().1, "/side:3 wip");
    }

    /// The same commands route normally once the turn settles (idle context).
    #[test]
    fn session_mutating_commands_proceed_when_idle() {
        for (input, owner) in [
            ("/compact", "send_acp"),
            ("/fork wip", "fork_session"),
            ("/side 0 wip", "fork_session"),
        ] {
            let (ctx, result) = run(input);
            assert!(
                result.is_ok(),
                "{input} should proceed when idle: {result:?}"
            );
            assert_eq!(ctx.last().0, owner, "{input} should reach its owning route");
        }
    }

    /// bc#4839: a wire-protocol method name is internal jargon and must never
    /// surface as a user notice. Every ACP-sender command authors its own
    /// plain-language confirmation at the dispatch call site; this pins that
    /// none of those notices leaks a raw method token (the old
    /// `Sent session/set_config_option.` grey bullet). Typed over the notice the
    /// dispatcher actually returns and the protocol method constants — not a
    /// substring sweep of the binary.
    #[test]
    fn acp_sender_notices_are_free_of_wire_method_names() {
        // The full set of wire methods any ACP-sender command can dispatch.
        let wire_methods = [method::SESSION_FORK, method::SESSION_SET_CONFIG_OPTION];
        let acp_commands = ["/fork wip", "/side 0 wip", "/compact be terse"];
        for input in acp_commands {
            let (ctx, result) = run(input);
            // It really did route to the wire sender (guards against the notice
            // check passing vacuously because dispatch changed).
            let owner = if input.starts_with("/fork") || input.starts_with("/side") {
                "fork_session"
            } else {
                "send_acp"
            };
            assert_eq!(ctx.last().0, owner, "{input} should reach its owning route");
            let notice = result
                .unwrap_or_else(|err| panic!("{input} should succeed: {err}"))
                .unwrap_or_else(|| panic!("{input} should surface a confirmation notice"));
            for wire_method in wire_methods {
                assert!(
                    !notice.contains(wire_method),
                    "{input} notice leaked wire method {wire_method}: {notice}"
                );
            }
            // Catch any raw namespaced method token, even one not enumerated
            // above (all ACP wire methods are `namespace/verb` or `agent_*`).
            for token in ["session/", "tool/", "agent_", "fs/"] {
                assert!(
                    !notice.contains(token),
                    "{input} notice contains raw wire token {token:?}: {notice}"
                );
            }
        }
    }

    #[test]
    fn account_family_routes_to_account_action() {
        assert_routes("/keys", "account_action");
    }

    #[test]
    fn memory_family_routes_to_memory_action() {
        assert_routes("/memory list", "memory_action");
        assert_routes("/checks set test make test", "memory_action");
        assert_routes("/skill list", "memory_action");
        assert_routes("/skills on", "memory_action");
        assert_routes("/learn status", "memory_action");
        assert_routes("/harn-skills", "memory_action");
    }

    #[test]
    fn tool_call_family_routes_to_tool_call_action() {
        assert_routes("/copy 3", "tool_call_action");
        assert_routes("/expand all", "tool_call_action");
        assert_routes("/x all", "tool_call_action"); // alias
        assert_routes("/peek", "tool_call_action");
        assert_routes("/restore last", "tool_call_action");
        assert_routes("/retry", "tool_call_action");
        assert_routes("/rewind", "tool_call_action");
        assert_routes("/rewind redo", "tool_call_action");
        assert_routes("/debug", "tool_call_action");
        assert_routes("/show-paste", "tool_call_action");
    }

    #[test]
    fn review_actions_route_to_review_action() {
        assert_routes("/review apply", "review_action");
        assert_eq!(
            run("/review apply --mode staged").0.last().1,
            "apply --mode staged"
        );
        // The structural-overlay toggle is a `/review` subcommand too.
        assert_routes("/review structural", "review_action");
        assert_eq!(run("/review structural").0.last().1, "structural");
    }

    #[test]
    fn feedback_family_routes_to_feedback_action() {
        assert_routes("/good nice", "feedback_action");
        assert_routes("/g", "feedback_action"); // alias
        assert_eq!(run("/good nice").0.last().1, "/good:Some(\"good\")");
        assert_eq!(run("/bad").0.last().1, "/bad:Some(\"bad\")");
        assert_eq!(run("/feedback note hi").0.last().1, "/feedback:None");
    }

    #[test]
    fn attach_routes_to_attach_action() {
        assert_routes("/attach url --session x", "attach_action");
    }

    #[test]
    fn anchor_family_routes_to_anchor_action() {
        assert_routes("/roots", "anchor_action");
        assert_routes("/add-root /tmp", "anchor_action");
        assert_routes("/reanchor /tmp", "anchor_action");
        assert_routes("/fork-to-new-session /tmp", "anchor_action");
    }

    #[test]
    fn apply_and_discard_route_to_apply_command_action() {
        assert_routes("/apply", "apply_command_action");
        assert_routes("/discard-staged", "apply_command_action");
    }

    #[test]
    fn permissions_and_approvals_route_to_permissions_action() {
        assert_routes("/permissions", "permissions_action");
        assert_routes("/approvals", "permissions_action");
    }

    #[test]
    fn consequential_action_commands_route_to_the_ledger_owner() {
        assert_routes("/activity", "external_actions_action");
        assert_routes("/spend", "external_actions_action");
        assert_routes("/safety", "external_actions_action");
    }

    #[test]
    fn personal_details_route_to_the_protected_profile_owner() {
        assert_routes("/personal-details", "protected_profile_action");
    }

    #[test]
    fn integrations_family_routes_to_integrations_action() {
        assert_routes("/mcp", "integrations_action");
        assert_routes("/services", "integrations_action");
        assert_routes("/lsp", "integrations_action");
    }

    #[test]
    fn voice_routes_to_voice_action() {
        assert_routes("/voice", "voice_action");
    }

    #[test]
    fn restart_harn_routes_to_restart_harn() {
        assert_routes("/restart-harn", "restart_harn");
    }

    #[test]
    fn model_with_no_args_routes_to_run_app_command() {
        // The no-arg picker-open form is delegated to the app handler too so its
        // turn-active guard applies before any overlay opens; the handler opens
        // the picker itself when there are no args.
        assert_routes("/model", "run_app_command");
        assert_eq!(run("/model").0.last().1, "/model");
    }

    #[test]
    fn model_with_args_routes_to_run_app_command() {
        assert_routes("/model set effort high", "run_app_command");
    }

    #[test]
    fn setup_routes_to_run_app_command() {
        assert_routes("/setup", "run_app_command");
        assert_eq!(run("/setup status").0.last().1, "/setup");
    }

    #[test]
    fn headless_family_routes_to_run_app_command() {
        for input in [
            "/portal open",
            "/notify status",
            "/notify on",
            "/gui open",
            "/open-gui src/main.rs --line 7",
            "/usage 7d",
            "/analyze-feedback",
            "/guard status",
            "/ollama status",
            "/llama-server status",
            "/llama status", // alias
            "/workflow list",
            "/context status",
            "/library list",
            "/workflows",
            "/persona list",
            "/persona disable merge_captain",
            "/persona tick merge_captain",
            "/persona trigger merge_captain fixture.json",
            "/persona spend merge_captain --usd 1.25",
            "/merge-captain sweep",
            "/scan",
            "/worktree-prune",
            "/worktree-prune --apply",
            "/disk-doctor", // alias
            "/env show",
            "/eval fixture",
            "/monitor-pr 42",
            "/inbox",
            "/session list",
            "/import-pack fixture.harnpack",
            "/doctor",
            "/settings",
            "/report the diff view froze",
        ] {
            assert_routes(input, "run_app_command");
        }
    }

    #[test]
    fn plan_with_task_submits_prompt_else_sets_mode() {
        assert_routes("/plan", "set_mode");
        assert_eq!(run("/plan").0.last().1, "plan");
        assert_routes("/plan do the thing", "run_app_command");
        assert_eq!(run("/plan do the thing").0.last().1, "/plan");
    }

    /// Exhaustiveness guard: every registered command (canonical + every
    /// alias) must dispatch without hitting the "registered but no route"
    /// fallback or the unknown-command error.
    #[test]
    fn every_registered_command_dispatches() {
        let flags = launch_flags(true);
        for command in COMMANDS {
            for name in std::iter::once(&command.name).chain(command.aliases.iter()) {
                let mut ctx = MockContext::default();
                let parsed = parse(name).expect("registered name parses");
                let result = dispatch_with_flags(&mut ctx, &parsed, &flags);
                assert!(
                    result.is_ok(),
                    "{name} did not dispatch cleanly: {result:?}"
                );
                assert_eq!(ctx.calls.len(), 1, "{name} recorded != 1 call");
                let unrouted = ctx
                    .calls
                    .iter()
                    .any(|(_, detail)| detail.contains("no dispatch route"));
                assert!(!unrouted, "{name} hit the unrouted fallback");
            }
        }
    }
}
