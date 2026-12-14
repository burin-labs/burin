use burin_tui_protocol::{HarnAgentTerminalClass, HarnPromptErrorData, HarnPromptFailureKind};
#[cfg(test)]
use burin_tui_session_core::classify_turn_stop;
use burin_tui_session_core::{
    connection_failure_notice, key_rejected_notice, runtime_exit_notice, turn_stop_notice,
    KeyRejectionProvider, TurnStopClass,
};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct ErrorNotice {
    pub transcript: String,
    pub status: String,
}

/// Apply the terminal surface's affordances and route to the shared notice.
#[cfg(test)]
fn turn_error_notice(raw: &str, model_tag: Option<&str>) -> ErrorNotice {
    turn_error_notice_for_prompt_failure(classify_turn_stop(raw), raw, model_tag, None)
}

#[cfg(test)]
pub(super) fn turn_error_notice_for_prompt_failure(
    class: TurnStopClass,
    raw: &str,
    model_tag: Option<&str>,
    prompt_failure: Option<&HarnPromptErrorData>,
) -> ErrorNotice {
    turn_error_notice_for_prompt_failure_with_completed_commands(
        class,
        raw,
        model_tag,
        prompt_failure,
        None,
        None,
    )
}

pub(super) fn turn_error_notice_for_prompt_failure_with_completed_commands(
    class: TurnStopClass,
    raw: &str,
    model_tag: Option<&str>,
    prompt_failure: Option<&HarnPromptErrorData>,
    completed_commands: Option<u64>,
    provider_name: Option<&str>,
) -> ErrorNotice {
    if prompt_failure.is_none_or(|data| data.terminal_class == HarnAgentTerminalClass::GenericThrow)
        && file_descriptor_limit_exhausted(raw)
    {
        let count = completed_commands
            .map(|count| format!(" after {count} commands"))
            .unwrap_or_default();
        return ErrorNotice {
            transcript: format!(
                "This session ran out of file handles{count}. Burin kept the transcript intact; restart Burin, reopen this conversation, and resend the last message."
            ),
            status: "Session ran out of file handles. Restart Burin to continue.".to_string(),
        };
    }
    let terminal_class = prompt_failure
        .map(|data| data.terminal_class.clone())
        .unwrap_or_else(|| HarnAgentTerminalClass::from_wire(class.as_str()));
    let notice = match prompt_failure.and_then(HarnPromptErrorData::failure_kind) {
        Some(HarnPromptFailureKind::ProviderConnectionFailed) => {
            connection_failure_notice(Some("`/model`"))
        }
        Some(HarnPromptFailureKind::ProviderKeyRejected) => {
            let provider = prompt_failure
                .filter(|failure| !failure.route_unknown)
                .and_then(|failure| failure.provider.as_deref())
                .map(|id| KeyRejectionProvider {
                    id: id.to_string(),
                    display_name: provider_name.unwrap_or(id).to_string(),
                });
            key_rejected_notice(provider.as_ref(), Some("`/model`"))
        }
        None => turn_stop_notice(
            &terminal_class,
            Some("`/model`"),
            prompt_failure.and_then(|data| data.message.as_deref()),
        ),
    };
    ErrorNotice {
        transcript: with_model_tag(
            &notice.transcript,
            if notice.show_route { model_tag } else { None },
        ),
        status: notice.status,
    }
}

fn file_descriptor_limit_exhausted(raw: &str) -> bool {
    raw.contains("Too many open files") && raw.contains("os error 24")
}

/// Append a model label to a transcript line
/// when one is supplied and non-empty; otherwise return the base unchanged (so
/// the no-tag call path stays byte-identical). The status line is deliberately
/// untagged — it is the compact one-liner and its wording is asserted elsewhere.
fn with_model_tag(base: &str, model_tag: Option<&str>) -> String {
    match model_tag.map(str::trim).filter(|tag| !tag.is_empty()) {
        Some(tag) => format!("{base} ({tag})"),
        None => base.to_string(),
    }
}

pub(super) fn engine_exit_notice(_reason: Option<&str>) -> ErrorNotice {
    let notice = runtime_exit_notice(Some("`/model`"));
    ErrorNotice {
        transcript: notice.transcript,
        status: notice.status,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_session_core::{StopEvidence, TerminalStop};
    use serde_json::json;

    #[test]
    fn error_frames_and_terminal_checkpoints_share_stop_recovery() {
        let unknown = HarnAgentTerminalClass::Unrecognized("future_stop_class".into());
        for typed in HarnAgentTerminalClass::KNOWN.iter().chain([&unknown]) {
            let class = burin_tui_session_core::turn_stop_class_for(typed);
            let data = HarnPromptErrorData::decode(&json!({
                "schema": "harn.acp.prompt_error.v1", "terminalClass": typed.as_str(),
                "message": "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com",
                "detail": "opaque internal provider diagnostic",
            }))
            .expect("typed error reached");
            let error = turn_error_notice_for_prompt_failure(
                class,
                "opaque internal provider diagnostic",
                None,
                Some(&data),
            );
            let stop = TerminalStop::from_checkpoint(&json!({
                "kind": "provider_error", "terminalClass": typed.as_str(),
                "message": "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com",
                "detail": "opaque internal provider diagnostic",
            }))
            .expect("a typed stop checkpoint");
            let interactive =
                stop.summary_with_model_selector(&StopEvidence::default(), Some("`/model`"));
            assert_eq!(interactive, error.transcript, "{class:?}");
            let headless = stop.summary(&StopEvidence::default());
            assert!(
                !headless.contains("/model"),
                "headless has no slash command"
            );
            assert!(!interactive.contains("opaque internal"));
            assert_eq!(
                interactive.contains("Your gateway allowance is used up"),
                typed == &HarnAgentTerminalClass::ManagedAllowanceUnavailable
            );
            assert!(stop.machine_reason().contains("opaque internal"));
        }
    }

    #[test]
    fn descriptor_exhaustion_names_the_resource_and_measured_command_count() {
        let raw = "error: could not open session lease /tmp/project.lock: Too many open files (os error 24), kind: agent_loop_initialization_failed";
        let notice = turn_error_notice_for_prompt_failure_with_completed_commands(
            TurnStopClass::GenericThrow,
            raw,
            None,
            None,
            Some(225),
            None,
        );

        assert!(notice
            .transcript
            .contains("ran out of file handles after 225 commands"));
        assert!(notice.transcript.contains("restart Burin"));
        assert!(!notice.transcript.contains("session lease"));
        assert!(!notice.transcript.contains("project.lock"));
        assert!(!notice.transcript.contains("os error 24"));
    }

    #[test]
    fn typed_provider_facts_take_precedence_over_resource_words_in_diagnostics() {
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_content_policy",
        }))
        .expect("typed provider refusal");
        let notice = turn_error_notice_for_prompt_failure_with_completed_commands(
            TurnStopClass::ProviderContentPolicy,
            "provider diagnostic: Too many open files (os error 24)",
            None,
            Some(&data),
            Some(225),
            None,
        );
        assert!(notice.transcript.contains("content policy"));
        assert!(!notice.transcript.contains("file handles"));
        assert!(!notice.transcript.contains("225 commands"));
    }

    #[test]
    fn a_prompt_failure_from_a_rejected_key_names_the_provider() {
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_misconfigured",
            "reason": "auth_failure",
            "provider": "groq",
        }))
        .expect("typed key refusal");
        let notice = turn_error_notice_for_prompt_failure_with_completed_commands(
            TurnStopClass::ProviderMisconfigured,
            "groq HTTP 401 Unauthorized [auth_failure]",
            None,
            Some(&data),
            None,
            Some("Groq"),
        );
        assert!(
            notice.transcript.starts_with("Groq rejected your API key."),
            "{}",
            notice.transcript
        );
        assert!(!notice.transcript.contains("HTTP 401"));
    }

    #[test]
    fn an_ordinary_lease_error_does_not_claim_descriptor_exhaustion() {
        let raw = "could not open session lease: permission denied";
        let notice = turn_error_notice_for_prompt_failure_with_completed_commands(
            TurnStopClass::GenericThrow,
            raw,
            None,
            None,
            Some(225),
            None,
        );

        assert!(!notice.transcript.contains("file handles"));
        assert!(!notice.transcript.contains("225 commands"));
        assert!(!notice.transcript.contains("permission denied"));
        assert_eq!(
            notice.transcript,
            turn_stop_notice(
                &HarnAgentTerminalClass::GenericThrow,
                Some("`/model`"),
                None
            )
            .transcript
        );
    }

    #[test]
    fn an_unrecognized_terminal_class_offers_an_update_without_wire_values() {
        let raw = "session/prompt error [-32000] Thrown: policy stopped the loop";
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "policy_context_exhausted",
        }))
        .expect("open vocabulary decodes");
        let class = burin_tui_session_core::classify_prompt_error(
            raw,
            Some(&json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "policy_context_exhausted",
            })),
        );
        assert_eq!(class, TurnStopClass::UnrecognizedTerminalClass);
        let notice = turn_error_notice_for_prompt_failure(class, raw, None, Some(&data));
        assert!(
            notice.transcript.contains("Update Burin"),
            "{}",
            notice.transcript
        );
        assert!(
            notice.status.contains("unknown reason"),
            "{}",
            notice.status
        );
        let generic =
            turn_error_notice_for_prompt_failure(TurnStopClass::GenericThrow, raw, None, None);
        assert_ne!(notice.status, generic.status);
        assert!(!notice.transcript.contains("policy_context_exhausted"));
    }

    /// A gateway spend pause points at the provider account and names the route.
    #[test]
    fn managed_spend_pause_points_at_the_provider_account_and_route() {
        let raw = "HTTP 429 Managed AI is paused";
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "managed_spend_paused",
            "kind": "terminal",
            "reason": "managed_spend_paused",
        });
        let class = burin_tui_session_core::classify_prompt_error(raw, Some(&data));
        assert_eq!(class, TurnStopClass::ManagedSpendPaused);
        let decoded = HarnPromptErrorData::decode(&data).expect("open vocabulary decodes");
        let notice =
            turn_error_notice_for_prompt_failure(class, raw, Some("gateway/model"), Some(&decoded));
        assert!(
            notice
                .transcript
                .contains("provider or gateway paused this request"),
            "{}",
            notice.transcript
        );
        assert!(
            notice.transcript.ends_with("(gateway/model)"),
            "{}",
            notice.transcript
        );
        assert!(!notice.transcript.contains("burincode.com"));
        let billing =
            turn_error_notice_for_prompt_failure(TurnStopClass::ProviderBilling, raw, None, None);
        assert_ne!(notice.status, billing.status);
    }

    #[test]
    fn managed_allowance_error_preserves_the_gateway_remedy_and_hides_transport_diagnostics() {
        let message =
            "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com";
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1", "terminalClass": "managed_allowance_unavailable",
            "reason": "managed_allowance_unavailable", "message": message,
            "detail": "burin HTTP 402 transport-only"
        }))
        .unwrap();
        let notice = turn_error_notice_for_prompt_failure(
            TurnStopClass::ManagedAllowanceUnavailable,
            "provider billing",
            Some("gateway/model"),
            Some(&data),
        );
        assert_eq!(notice.transcript, format!("{message} (gateway/model)"));
        assert_eq!(notice.status, message);
    }

    /// A typed connection failure must beat both the broad terminal class and
    /// misleading prose, and must name the route the facts report.
    #[test]
    fn typed_connection_failure_overrides_misleading_class_and_prose() {
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_unavailable",
            "kind": "transient",
            "reason": "network_error",
            "provider": "fireworks",
            "model": "accounts/fireworks/models/gpt-oss-120b"
        }))
        .expect("typed prompt failure");

        let notice = turn_error_notice_for_prompt_failure(
            TurnStopClass::RateLimited,
            "misleading 429 path",
            data.route_tag().as_deref(),
            Some(&data),
        );

        assert!(notice
            .transcript
            .contains("could not reach the model provider"));
        assert!(notice.transcript.contains("/model"));
        assert!(notice
            .transcript
            .contains("fireworks/accounts/fireworks/models/gpt-oss-120b"));
        assert!(!notice.transcript.contains("rate limit"));
    }

    #[test]
    fn selected_provider_failure_names_a_known_route_without_claiming_other_models_failed() {
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_misconfigured",
            "provider": "anthropic",
            "model": "claude-haiku-5-5"
        }))
        .expect("typed prompt failure");
        let notice = turn_error_notice_for_prompt_failure(
            TurnStopClass::ProviderMisconfigured,
            "private boundary detail",
            data.route_tag().as_deref(),
            Some(&data),
        );
        assert!(
            notice.transcript.contains("a model for this request"),
            "{}",
            notice.transcript
        );
        assert!(
            notice.transcript.contains("claude-haiku-5-5"),
            "{}",
            notice.transcript
        );
        assert!(
            !notice.transcript.contains("No model is ready"),
            "{}",
            notice.transcript
        );
        assert!(!notice.transcript.contains("private boundary detail"));
    }

    #[test]
    fn typed_provider_connection_failure_has_plain_recovery_steps() {
        let data = HarnPromptErrorData::decode(&json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_unavailable",
            "category": "transient_network",
            "kind": "transient",
            "reason": "network_error",
            "provider": "anthropic",
            "model": "claude-sonnet-4-6"
        }))
        .expect("typed prompt failure");

        let notice = turn_error_notice_for_prompt_failure(
            TurnStopClass::ProviderUnavailable,
            "opaque provider transport error",
            data.route_tag().as_deref(),
            Some(&data),
        );

        let shared = connection_failure_notice(Some("`/model`"));
        assert_eq!(
            notice.transcript,
            with_model_tag(&shared.transcript, data.route_tag().as_deref())
        );
        assert_eq!(notice.status, shared.status);
        let checkpoint = burin_tui_session_core::TerminalStop::from_checkpoint(&json!({
            "kind": "provider_error",
            "terminalClass": "provider_unavailable",
            "reason": "network_error",
            "message": "opaque provider transport error"
        }))
        .expect("matching typed network checkpoint");
        let checkpoint_notice = checkpoint.summary_with_model_selector(
            &burin_tui_session_core::StopEvidence::default(),
            Some("`/model`"),
        );
        assert!(
            checkpoint_notice.contains(&shared.transcript),
            "{checkpoint_notice}"
        );

        assert!(notice
            .transcript
            .contains("could not reach the model provider"));
        assert!(notice.transcript.contains("network connection"));
        assert!(notice.transcript.contains("/model"));
        assert!(!notice.transcript.contains("transport"));
    }

    #[test]
    fn tool_policy_error_is_actionable_and_sanitized() {
        let notice = turn_error_notice(
            "Thrown: Error [tool_rejected]: bridged builtin 'evaluate_burin_user_reminder_rules' exceeds execution policy; declare an explicit capability/tool surface instead --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/loop.harn:1822:46 | 1822 | let run = agent_loop(message, system_body, opts)",
            None,
        );

        assert!(notice.transcript.contains("configured policy"));
        assert!(notice.transcript.contains("settings or permissions"));
        assert!(!notice.transcript.contains("tool_rejected"));
        assert!(!notice.transcript.contains("evaluate_burin"));
        assert!(!notice.transcript.contains("/Users/"));
        assert_eq!(
            notice.status,
            turn_stop_notice(
                &HarnAgentTerminalClass::ToolPolicyRejected,
                Some("`/model`"),
                None
            )
            .status
        );
    }

    #[test]
    fn host_bridge_unimplemented_minus_32601_is_sanitized_single_line() {
        // The turn-killing host-bridge throw from the field: a multi-line harn
        // diagnostic with the `-32601` code, the internal fn name, a file path,
        // the source-line echo, and a caret underline row.
        let notice = turn_error_notice(
            "error: Thrown: Runtime error: Host error (-32601): host bridge tool 'evaluate_burin_user_reminder_rules' is not implemented by BurinHostResponder\n --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn:2536:46\n 2536 |       let effects = evaluate_burin_user_reminder_rules(ctx)\n      |                                              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^",
            None,
        );

        assert!(notice.transcript.contains("required tool"));
        assert!(notice.transcript.contains("/restart-harn"));
        assert_eq!(
            notice.status,
            turn_stop_notice(
                &HarnAgentTerminalClass::HostBridgeUnimplemented,
                Some("`/model`"),
                None
            )
            .status
        );

        // No raw runtime noise reaches the user verbatim.
        assert!(!notice.transcript.contains("-32601"));
        assert!(!notice.transcript.contains("BurinHostResponder"));
        assert!(!notice
            .transcript
            .contains("evaluate_burin_user_reminder_rules"));
        assert!(!notice.transcript.contains("Thrown"));
        assert!(!notice.transcript.contains("/Users/"));
        assert!(!notice.transcript.contains(".harn:"));
        assert!(!notice.transcript.contains('^'));
        // Single clean line — no leaked newlines from the multi-line diagnostic.
        assert!(!notice.transcript.contains('\n'));
        assert!(!notice.status.contains('\n'));
    }

    #[test]
    fn fallback_keeps_multiline_diagnostics_out_of_the_primary_notice() {
        let notice = turn_error_notice(
            "error: Thrown: Runtime error: something unexpected went wrong internally\n --> /Users/me/proj/lib/foo.harn:42:7\n 42 |       do_the_thing(x)\n    |       ^^^^^^^^^^^^",
            None,
        );

        assert_eq!(
            notice.transcript,
            turn_stop_notice(
                &HarnAgentTerminalClass::GenericThrow,
                Some("`/model`"),
                None
            )
            .transcript
        );
        assert!(!notice.transcript.contains('^'));
        assert!(!notice.transcript.contains("42 |"));
        assert!(!notice.transcript.contains("/Users/"));
        assert!(!notice.transcript.contains("Thrown"));
        assert!(!notice.transcript.contains('\n'));
        assert_eq!(
            notice.status,
            turn_stop_notice(
                &HarnAgentTerminalClass::GenericThrow,
                Some("`/model`"),
                None
            )
            .status
        );
    }

    #[test]
    fn model_configuration_error_points_to_model_and_keys() {
        let notice = turn_error_notice("No LLM provider configured: missing API key", None);

        assert!(notice.transcript.contains("/model"));
        assert!(notice.transcript.contains("`/keys`"));
        assert_eq!(
            notice.status,
            turn_stop_notice(
                &HarnAgentTerminalClass::ProviderMisconfigured,
                Some("`/model`"),
                None
            )
            .status
        );
        assert!(!notice.status.contains("No model"));
    }

    #[test]
    fn typed_resource_contention_has_actionable_local_runtime_wording() {
        let notice = turn_error_notice_for_prompt_failure(
            TurnStopClass::ResourceBusy,
            "session_store: database is locked",
            Some("anthropic/claude-sonnet-4-6"),
            None,
        );

        assert_eq!(
            notice,
            ErrorNotice {
                transcript: "Burin's local session store is temporarily busy, so the turn did not finish. Wait a moment, then resend the message."
                    .to_string(),
                status: "Session store busy. Wait a moment, then resend.".to_string(),
            }
        );
        assert!(!notice.transcript.contains("database is locked"));
        assert!(!notice.transcript.contains("anthropic"));
    }

    #[test]
    fn fallback_keeps_short_causes_in_diagnostics() {
        let notice = turn_error_notice(
            "Thrown: Error: failed to connect to provider\n --> /tmp/project/file.harn:12:3\n 12 | bad()\n    ^^^^",
            None,
        );

        assert_eq!(
            notice.transcript,
            turn_stop_notice(
                &HarnAgentTerminalClass::GenericThrow,
                Some("`/model`"),
                None
            )
            .transcript
        );
        assert!(!notice.transcript.contains("/tmp"));
        assert!(!notice.transcript.contains("^^^^"));
    }

    #[test]
    fn engine_exit_asks_for_restart_without_raw_prefix() {
        let notice = engine_exit_notice(Some("engine exited: panic at /tmp/runtime.rs:1"));

        assert!(notice.transcript.contains("/restart-harn"));
        assert!(!notice.transcript.contains("/tmp/runtime.rs"));
        assert_eq!(notice.status, runtime_exit_notice(Some("`/model`")).status);
    }

    #[test]
    fn raw_failures_select_the_shared_notice_for_their_class() {
        let cases = [
            (
                "Thrown: Error [tool_rejected]: bridged builtin 'x' exceeds execution policy",
                TurnStopClass::ToolPolicyRejected,
            ),
            (
                "No LLM provider configured: missing API key",
                TurnStopClass::ProviderMisconfigured,
            ),
            (
                "unauthorized: invalid credential for model anthropic/claude",
                TurnStopClass::ProviderMisconfigured,
            ),
            (
                "provider error: 429 Too Many Requests: rate limit exceeded",
                TurnStopClass::RateLimited,
            ),
            (
                "the model request timed out after 120s",
                TurnStopClass::Timeout,
            ),
            (
                "session/prompt error [-32000]: Thrown: agent_loop: tool_caller result missing `tool_name`",
                TurnStopClass::AgentLoopProtocolFailure,
            ),
            (
                "harn binary not found on PATH",
                TurnStopClass::GenericThrow,
            ),
        ];
        for (raw, class) in cases {
            let shared = turn_stop_notice(
                &HarnAgentTerminalClass::from_wire(class.as_str()),
                Some("`/model`"),
                None,
            );
            assert_eq!(
                turn_error_notice(raw, None).status,
                shared.status,
                "input: {raw:?}"
            );
            assert_eq!(turn_error_notice(raw, None).transcript, shared.transcript);
        }
    }

    /// Reconciliation guard: the interactive notice is byte-identical even on a
    /// multi-signature collision string (provider misconfig surfaced through the
    /// agent loop). Interactive already prioritized the concrete provider cause,
    /// so unifying the classifier does not move it.
    #[test]
    fn collision_string_interactive_notice_unchanged() {
        let notice = turn_error_notice(
            "session/prompt error [-32000]: Thrown: agent_loop: No LLM provider configured: missing API key",
            None,
        );
        assert_eq!(
            notice.status,
            turn_stop_notice(
                &HarnAgentTerminalClass::ProviderMisconfigured,
                Some("`/model`"),
                None
            )
            .status
        );
        assert!(notice.transcript.contains("/model"));
        assert!(notice.transcript.contains("`/keys`"));
    }
}
