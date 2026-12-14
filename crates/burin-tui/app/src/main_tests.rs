use super::*;

/// The interactive entry point delivers resolved agent and signal settings.
#[test]
fn the_interactive_pipeline_input_delivers_the_agent_settings() {
    use burin_tui_util::signals_config::SignalsConfig;
    let mut agent = burin_tui_util::agent_config::AgentConfig::default();
    agent.terminal_wrapup.enabled = false;
    let signals = SignalsConfig {
        enabled: false,
        ..Default::default()
    };
    let overlay = interactive_pipeline_input_overlay(
        &burin_tui_util::session_config::SessionConfig::default(),
        &agent,
        &signals,
        serde_json::Map::new(),
    );
    assert_eq!(overlay["signals"]["enabled"], false);
    assert_eq!(
        overlay.get("terminal_wrapup_enabled"),
        Some(&serde_json::Value::Bool(false))
    );
    assert!(overlay.contains_key("terminal_wrapup_enabled"));
}

/// bc#8443 follow-up. The interactive entry point must carry the approval
/// half of the profile choice, not leave it at the struct default.
///
/// This drives the real constructor `main` uses. Before the fix it built
/// `HostConfig` with `..Default::default()` and no assignment, so the first
/// assertion failed while everything else about the run looked correct —
/// the sandbox was widened and Harn still refused every outside path.
///
/// The second half is the direction control and carries the proof: a
/// constructor that hardcoded `true` would satisfy the first assertion on
/// its own.
#[test]
fn the_interactive_host_config_carries_the_profiles_path_authority() {
    let granted = interactive_host_config(true, serde_json::Map::new());
    assert!(
        granted.external_path_authority,
        "an unconfined interactive run must reach the approval policy with its authority"
    );

    let confined = interactive_host_config(false, serde_json::Map::new());
    assert!(
        !confined.external_path_authority,
        "a confining interactive run must NOT be handed external path authority"
    );
}

/// bc#9209. Under ACP the pipeline's stdout is assistant text, so the
/// interactive surface must switch the edit receipts off or they open the
/// reply glued together. A user overlay cannot switch them back on.
#[test]
fn the_interactive_host_config_keeps_edit_receipts_out_of_the_reply() {
    let mut overlay = serde_json::Map::new();
    overlay.insert(
        EMIT_WRITE_STDOUT_MARKERS_KEY.to_string(),
        serde_json::Value::Bool(true),
    );
    let config = interactive_host_config(true, overlay);
    assert_eq!(
        config
            .pipeline_input_overlay
            .get(EMIT_WRITE_STDOUT_MARKERS_KEY),
        Some(&serde_json::Value::Bool(false)),
    );
}

/// The predicate both entry points read is one answer per profile, and
/// exhaustive: a new profile variant reds this match rather than silently
/// inheriting whichever branch happened to catch it.
#[test]
fn external_path_authority_is_granted_by_exactly_the_unconfined_profile() {
    for choice in burin_tui_engine::SandboxProfileChoice::ALL {
        let expected = match choice {
            burin_tui_engine::SandboxProfileChoice::Unrestricted => true,
            burin_tui_engine::SandboxProfileChoice::Worktree
            | burin_tui_engine::SandboxProfileChoice::Review => false,
        };
        assert_eq!(
            burin_tui_engine::external_path_authority(choice),
            expected,
            "{} resolved the wrong path authority",
            choice.as_str()
        );
    }
}

#[test]
fn embedded_harn_log_level_suppresses_info_logs_by_default() {
    assert_eq!(embedded_harn_log_level(None, None, None), Some("error"));
    assert_eq!(
        embedded_harn_log_level(Some("warn"), None, None),
        Some("error")
    );
    assert_eq!(embedded_harn_log_level(None, Some("1"), None), None);
    assert_eq!(embedded_harn_log_level(None, None, Some("trace")), None);
    assert_eq!(
        embedded_harn_log_level(None, Some("0"), Some("false")),
        Some("error")
    );
}

#[test]
fn startup_grounding_records_diagnostics_without_transcript_noise() {
    let mut app = App::new();
    apply_startup_grounding(
        &mut app,
        StartupGrounding {
            user_messages: vec![
                "This session starts from a dirty Git checkout (3 changed paths).".to_string(),
            ],
            model_message: "Workspace startup advisory".to_string(),
        },
    );

    assert!(app.timeline.is_empty());
    assert!(app.ui.notice().is_none());
    assert_eq!(
        app.startup_diagnostics,
        vec![
            "Workspace check: This session starts from a dirty Git checkout (3 changed paths)."
                .to_string()
        ]
    );
}
