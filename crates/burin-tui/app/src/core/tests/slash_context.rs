use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::{ContextTokenBreakdown, ContextTokenSegment};
use serde_json::json;

#[test]
fn slash_context_reports_harn_context_token_breakdown_when_available() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-context".to_string());
    app.runtime
        .set_context_token_breakdown(ContextTokenBreakdown {
            provider: "openai".to_string(),
            model: "gpt-4o-mini".to_string(),
            call_id: "call-123".to_string(),
            iteration: 0,
            tool_format: "json".to_string(),
            input_tokens: 120,
            output_budget_tokens: 64,
            context_tokens: 184,
            message_count: 3,
            native_tool_count: 0,
            provider_tool_count: 0,
            segments: [
                ("system_prompt", "System prompt", 40),
                ("user_messages", "User messages", 70),
                ("output_budget", "Output budget", 64),
            ]
            .into_iter()
            .map(|(id, label, tokens)| ContextTokenSegment {
                id: id.to_string(),
                label: label.to_string(),
                tokens,
            })
            .collect(),
        });

    let report = run_command(&mut app, &transport, "/context")
        .expect("ok")
        .expect("context report");

    assert!(report.contains("Context for latest request"));
    assert!(report.contains("model: gpt-4o-mini via openai"));
    assert!(report.contains("made up of: 120 input + 64 reserved for the reply"));
    assert!(report.contains("session cache:"));
    assert!(!report.contains("cache (last call)"));
    assert!(report.contains("User messages"));
    assert!(report.contains("Output budget"));
    assert!(report.contains("System prompt"));
    // Protocol vocabulary belongs in the detailed view, not the default one.
    assert!(!report.contains("harn.llm.context_token_breakdown.v1"));
    assert!(!report.contains("system_prompt"));
}

/// Deliver a Harn `harn.llm.context_token_breakdown.v1` checkpoint the way the
/// runtime does — as a `typed_checkpoint` agent event — so these tests exercise
/// the real decode-and-store path, not just the renderer.
fn seed_context_breakdown(app: &mut App, provider: &str, model: &str) {
    let event = agent_event(
        "typed_checkpoint",
        json!({
            "checkpoint": {
                "schema": "harn.llm.context_token_breakdown.v1",
                "provider": provider,
                "model": model,
                "call_id": "call-123",
                "iteration": 3,
                "tool_format": "json",
                "message_count": 12,
                "native_tool_count": 31,
                "provider_tool_count": 2,
                "input_tokens": 40_000,
                "output_budget_tokens": 10_000,
                "context_tokens": 50_000,
                "segments": [
                    {"id": "system_prompt", "label": "System prompt", "tokens": 5_000},
                    {"id": "tool_results", "label": "Tool results", "tokens": 25_000},
                    {"id": "user_messages", "label": "User messages", "tokens": 10_000},
                    {"id": "output_budget", "label": "Output budget", "tokens": 10_000}
                ]
            }
        }),
    );
    apply_render_event(app, &event);
    assert!(
        app.runtime.context_token_breakdown().is_some(),
        "the checkpoint must be decoded and stored before /context can render it"
    );
}

#[test]
fn session_guidance_notice_and_context_detail_share_the_prompt_receipt() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let event = agent_event(
        "typed_checkpoint",
        json!({"checkpoint": {
            "schema": "burin.context_assembly_receipt.v1",
            "guidance_files_found": 3,
            "guidance_files": [
                {"path": "/home/test/.claude/CLAUDE.md", "scope": "user", "chars": 12, "delivered": true, "truncated": true},
                {"path": "AGENTS.md", "scope": "workspace", "chars": 19, "delivered": true, "truncated": false},
                {"path": "packages/a/AGENTS.md", "scope": "scoped", "chars": 90, "delivered": false, "truncated": false, "skipped": "outside_project"}
            ]
        }}),
    );
    apply_render_event(&mut app, &event);
    apply_render_event(&mut app, &event);

    let notices = app
        .timeline
        .items()
        .iter()
        .filter(|item| {
            matches!(
                &item.kind,
                burin_tui_state::TimelineKind::Notice(notice)
                    if notice.text.contains("Workspace guidance: 2 files loaded, 1 omitted")
            )
        })
        .count();
    assert_eq!(notices, 1, "first-turn notice must not repeat every turn");
    let outside = app.timeline.items().iter().filter(|item| {
        matches!(
            &item.kind,
            burin_tui_state::TimelineKind::Notice(notice)
                if notice.text == "packages/a/AGENTS.md leads to a file outside the project and wasn't read."
        )
    });
    assert_eq!(
        outside.count(),
        1,
        "the person is told which file was left out"
    );
    let early_report = run_command(&mut app, &transport, "/context")
        .expect("ok")
        .expect("guidance before model accounting");
    assert!(early_report.contains("Workspace guidance: 2 loaded, 1 omitted"));
    seed_context_breakdown(&mut app, "openai", "gpt-4o-mini");
    let report = run_command(&mut app, &transport, "/context")
        .expect("ok")
        .expect("context report");
    let personal = report
        .find("/home/test/.claude/CLAUDE.md (user, partly loaded)")
        .unwrap();
    let root = report.find("AGENTS.md (workspace, loaded)").unwrap();
    let omitted = report
        .find("packages/a/AGENTS.md (scoped, omitted)")
        .unwrap();
    assert!(
        personal < root && root < omitted,
        "resolver order must survive presentation: {report}"
    );
}

/// bc#4422 residual 1: absolute counts do not answer "how close am I to running
/// out". The denominator is the model's window from the generated provider
/// catalog (published here through the same live selection Harn budgets
/// against), never a table in the renderer.
#[test]
fn slash_context_reports_share_of_the_model_context_limit() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_context_breakdown(&mut app, "openai", "gpt-4o-mini");
    app.host_session_controls
        .set_selected_model("openai", "gpt-4o-mini", 200_000, Some("json"));

    let headroom = app.view().context_headroom.expect("measured headroom");
    assert_eq!(headroom.used_tokens, 50_000);
    assert_eq!(headroom.limit_tokens, Some(200_000));

    let report = run_command(&mut app, &transport, "/context")
        .expect("ok")
        .expect("context report");

    assert!(
        report.contains("in use: 50,000 of 200,000 tokens (25.0% of the context limit)"),
        "{report}"
    );
}

#[test]
fn context_headroom_replaces_the_last_request_on_a_new_checkpoint() {
    let mut app = App::new();
    seed_context_breakdown(&mut app, "openai", "gpt-4o-mini");
    app.host_session_controls
        .set_selected_model("openai", "gpt-4o-mini", 200_000, Some("json"));
    assert_eq!(app.view().context_headroom.unwrap().used_tokens, 50_000);

    let compacted = agent_event(
        "typed_checkpoint",
        json!({
            "checkpoint": {
                "schema": "harn.llm.context_token_breakdown.v1",
                "provider": "openai",
                "model": "gpt-4o-mini",
                "call_id": "call-after-compaction",
                "iteration": 4,
                "tool_format": "json",
                "message_count": 4,
                "native_tool_count": 0,
                "provider_tool_count": 0,
                "input_tokens": 10_000,
                "output_budget_tokens": 10_000,
                "context_tokens": 20_000,
                "segments": []
            }
        }),
    );
    apply_render_event(&mut app, &compacted);
    let headroom = app.view().context_headroom.expect("new measurement");
    assert_eq!(headroom.used_tokens, 20_000);
    assert_eq!(headroom.limit_tokens, Some(200_000));

    let view = app.view();
    let config =
        burin_tui_render::RenderConfig::resolve(false, &app.theme, app.runtime.mode(), false);
    let mut terminal =
        ratatui::Terminal::new(ratatui::backend::TestBackend::new(180, 8)).expect("terminal");
    terminal
        .draw(|frame| {
            let _ = crate::view::draw(frame, &view, &config);
        })
        .expect("draw");
    let rendered = terminal.backend().to_string();
    assert!(
        rendered
            .contains("ctx \u{25b0}\u{25b1}\u{25b1}\u{25b1}\u{25b1}\u{25b1}\u{25b1}\u{25b1} 10%"),
        "the new Harn checkpoint must replace the visible pre-compaction measurement:\n{rendered}"
    );
}

/// The graceful case the catalog makes real: a model with no declared window.
/// Absolute counts stay, the percentage is withheld rather than invented.
#[test]
fn slash_context_says_the_limit_is_unknown_instead_of_inventing_one() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    // A model the provider catalog does not carry, and no published window.
    seed_context_breakdown(&mut app, "ollama", "some-unlisted-local-model");

    let report = run_command(&mut app, &transport, "/context")
        .expect("ok")
        .expect("context report");

    assert!(
        report.contains(
            "in use: 50,000 tokens (no context limit declared for some-unlisted-local-model)"
        ),
        "{report}"
    );
    let headroom = report
        .lines()
        .find(|line| line.contains("in use:"))
        .expect("headroom line");
    assert!(
        !headroom.contains('%'),
        "no percentage without a limit: {headroom}"
    );
}

/// bc#4422 residual 2: `--verbose` was advertised but unhandled, so it fell
/// through to the profile-catalog pipeline. It now renders the same typed
/// segments in more detail, and never resurrects the profile dump.
#[test]
fn slash_context_verbose_details_the_same_typed_segments() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_context_breakdown(&mut app, "openai", "gpt-4o-mini");
    app.host_session_controls
        .set_selected_model("openai", "gpt-4o-mini", 200_000, Some("json"));

    let report = run_command(&mut app, &transport, "/context --verbose")
        .expect("ok")
        .expect("context report");

    // Everything the default view answers is still answered.
    assert!(
        report.contains("in use: 50,000 of 200,000 tokens"),
        "{report}"
    );
    assert!(report.contains("Tool results"), "{report}");
    // Plus detail drawn from the same typed checkpoint.
    assert!(report.contains("call: call-123 (iteration 3)"), "{report}");
    assert!(
        report.contains("assembled: 12 messages, 31 native tool schemas, 2 provider tools"),
        "{report}"
    );
    assert!(
        report.contains("harn.llm.context_token_breakdown.v1"),
        "{report}"
    );
    assert!(report.contains("system_prompt"), "{report}");
    assert!(
        report.contains("segments add up to 50,000, matching the reported total"),
        "{report}"
    );
    // Per-segment share of the model's window, only available in this view.
    assert!(report.contains("Of limit"), "{report}");
    // The dump this issue exists to replace must not come back.
    assert!(!report.contains("skills:"), "{report}");
    assert!(!report.contains("context_profile.disabled"), "{report}");

    // `-v` and the composed form reach the same view.
    for input in ["/context -v", "/context status --verbose"] {
        let same = run_command(&mut app, &transport, input)
            .expect("ok")
            .unwrap_or_default();
        assert_eq!(same, report, "{input}");
    }
}

/// An unrecognized argument used to land silently on the context-profile
/// pipeline. It is a usage error now, so a typo cannot masquerade as a feature.
#[test]
fn slash_context_rejects_unrecognized_arguments() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_context_breakdown(&mut app, "openai", "gpt-4o-mini");

    let error = run_command(&mut app, &transport, "/context --verbse")
        .expect_err("unrecognized argument should not be forwarded");
    assert!(error.contains("Usage: /context"), "{error}");
    assert!(error.contains("--verbose"), "{error}");
}

/// EVIDENCE-ONLY: prints the four rendered surfaces for bc#4422 review.
/// Run with `cargo test -p burin-tui-app --lib context_surface_evidence -- --nocapture --ignored`.
#[test]
#[ignore]
fn context_surface_evidence() {
    let (transport, _req_rx) = ChannelTransport::for_test();

    let mut known = App::new();
    seed_context_breakdown(&mut known, "openai", "gpt-4o-mini");
    known
        .host_session_controls
        .set_selected_model("openai", "gpt-4o-mini", 200_000, Some("json"));

    println!("\n===== /context (default, model with a known limit) =====");
    println!(
        "{}",
        run_command(&mut known, &transport, "/context")
            .expect("ok")
            .expect("report")
    );

    println!("\n===== /context --verbose (same model) =====");
    println!(
        "{}",
        run_command(&mut known, &transport, "/context --verbose")
            .expect("ok")
            .expect("report")
    );

    let mut unknown = App::new();
    seed_context_breakdown(&mut unknown, "ollama", "some-unlisted-local-model");
    println!("\n===== /context (model with NO declared limit) =====");
    println!(
        "{}",
        run_command(&mut unknown, &transport, "/context")
            .expect("ok")
            .expect("report")
    );

    println!("\n===== /context --verbose (model with NO declared limit) =====");
    println!(
        "{}",
        run_command(&mut unknown, &transport, "/context --verbose")
            .expect("ok")
            .expect("report")
    );

    println!("\n===== /context --verbse (unrecognized: usage error, not the profile dump) =====");
    println!(
        "{}",
        run_command(&mut unknown, &transport, "/context --verbse").expect_err("usage error")
    );
    println!("\n===== /context help =====");
    println!(
        "{}",
        run_command(&mut unknown, &transport, "/context help")
            .expect("ok")
            .expect("report")
    );
}
