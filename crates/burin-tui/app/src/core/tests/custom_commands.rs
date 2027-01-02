//! Custom markdown slash commands (#2220): dispatch as a prompt turn, builtin
//! precedence, picker integration, `/help` listing, and end-to-end loading
//! from a project root.

use super::super::actions::submit_prompt_without_checkpoint as submit_prompt;
use super::*;
use burin_tui_commands::{CustomCommandScope, CustomCommandSource, CustomSlashCommand};
use burin_tui_engine::ChannelTransport;
use burin_tui_state::AgentStatus;
use serde_json::json;

fn custom(name: &str, template: &str) -> CustomSlashCommand {
    CustomSlashCommand {
        name: name.to_string(),
        summary: format!("summary for {name}"),
        argument_hint: None,
        template: template.to_string(),
        scope: CustomCommandScope::Project,
        path: format!("/tmp/fake/{name}.md"),
        source: CustomCommandSource::MarkdownFile,
        allowed_tools: Vec::new(),
        model: None,
        agent: None,
        subtask: None,
        disable_model_invocation: false,
    }
}

fn type_line(app: &mut App, line: &str) {
    for ch in line.chars() {
        app.composer.insert_char(ch);
    }
}

fn visible_help(app: &App) -> &str {
    let burin_tui_state::TimelineKind::Notice(notice) = &app.timeline.items().last().unwrap().kind
    else {
        panic!("help must leave reference content in the transcript");
    };
    assert!(burin_tui_state::notice_visible_at(
        notice,
        burin_tui_state::TranscriptDensity::Minimal
    ));
    assert!(
        app.notice_text().is_none(),
        "help must not replace keyboard hints with a duplicate"
    );
    &notice.text
}

#[test]
fn custom_command_submits_rendered_template_as_prompt_turn() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.custom_commands = vec![custom("/fix-lint", "Run the linter and fix $ARGUMENTS.")];

    type_line(&mut app, "/fix-lint src/main.rs quickly");
    submit_prompt(&mut app, &transport).expect("submit");

    // The rendered template launched a normal prompt turn.
    assert!(app.is_turn_active());
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert_eq!(
        app.timeline.messages().last().unwrap().text,
        "Run the linter and fix src/main.rs quickly."
    );
    let frame = req_rx.try_recv().expect("a session/prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(
        frame["params"]["prompt"][0]["text"],
        json!("Run the linter and fix src/main.rs quickly.")
    );
}

#[test]
fn a_stopped_command_comes_back_as_it_was_typed() {
    let app_with_command = || {
        let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
        // The sent text looks like a command itself.
        app.custom_commands = vec![custom("/fix-lint", "/usr/bin/lint $ARGUMENTS")];
        app.session_id = Some("sess-1".into());
        app
    };
    let line = "/fix-lint \"src/my file.rs\"";

    // Held by Harn while a reply runs.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = app_with_command();
    app.active_prompt_id = Some(7);
    type_line(&mut app, line);
    submit_prompt(&mut app, &transport).expect("steer");
    let sent = req_rx.try_recv().expect("a delivery prompt")["params"]["prompt"].clone();
    assert_eq!(sent[0]["text"], "/usr/bin/lint src/my file.rs");
    super::super::events::cancel_turn(&mut app, &transport).expect("stop");
    while req_rx.try_recv().is_ok() {}
    app.forget_prompt_deliveries();
    assert_eq!(app.composer.text(), line);
    submit_prompt(&mut app, &transport).expect("send it again");
    let again = req_rx.try_recv().expect("a prompt")["params"]["prompt"].clone();
    assert_eq!(again, sent);

    // Held by Burin until the chat is open.
    let mut app = app_with_command();
    app.session_id = None;
    type_line(&mut app, line);
    submit_prompt(&mut app, &transport).expect("hold");
    assert_eq!(app.queued_prompts.len(), 1);
    super::super::events::cancel_turn(&mut app, &transport).expect("stop");
    assert_eq!(app.composer.text(), line);

    // A command that waits for the reply to end sends its text later.
    let mut app = app_with_command();
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;
    type_line(&mut app, "first");
    submit_prompt(&mut app, &transport).expect("queue");
    type_line(&mut app, "/plan tidy the parser");
    submit_prompt(&mut app, &transport).expect("defer");
    app.active_prompt_id = None;
    assert!(super::super::actions::run_deferred_conversation_command(
        &mut app, &transport
    ));
    super::super::events::cancel_turn(&mut app, &transport).expect("stop");
    app.forget_prompt_deliveries();
    assert_eq!(app.composer.text(), "first\n\n/plan tidy the parser");
}

/// The same text can come from a command, from Burin itself, and from the
/// keyboard. Only what was typed comes back, each in its own form.
#[test]
fn a_stop_tells_equal_texts_apart_by_who_wrote_them() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.custom_commands = vec![custom("/tests", "make the tests pass")];
    for line in ["/tests", "make the tests pass"] {
        type_line(&mut app, line);
        submit_prompt(&mut app, &transport).expect("steer");
    }
    app.send_as_burin(|app| app.submit_text(&transport, "carry on"))
        .expect("steer");
    type_line(&mut app, "carry on");
    submit_prompt(&mut app, &transport).expect("steer");
    // The steer a running turn gets for a new goal is part of the command.
    type_line(&mut app, "/goal set ship it");
    submit_prompt(&mut app, &transport).expect("defer");
    assert_eq!(app.prompt_deliveries.len(), 5);
    super::super::events::cancel_turn(&mut app, &transport).expect("stop");
    assert_eq!(app.notice_text(), Some("Turn cancelled."));
    app.forget_prompt_deliveries();
    assert_eq!(
        app.composer.text(),
        "/tests\n\nmake the tests pass\n\ncarry on\n\n/goal set ship it"
    );
    assert!(app.typed_for.is_empty());
}

#[test]
fn builtin_command_wins_over_custom_with_same_name() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    // The loader never registers a colliding name; even if one sneaks in, the
    // static registry must win at dispatch time.
    app.custom_commands = vec![custom("/theme", "Pretend to set the theme to $1.")];

    type_line(&mut app, "/theme light");
    submit_prompt(&mut app, &transport).expect("submit");

    assert_eq!(app.theme, "light", "builtin /theme handled the input");
    assert!(!app.is_turn_active(), "no prompt turn was launched");
    assert!(req_rx.try_recv().is_err(), "nothing was sent on the wire");
}

#[test]
fn unknown_command_still_errors_when_no_custom_match() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.custom_commands = vec![custom("/fix-lint", "Fix.")];

    type_line(&mut app, "/no-such-command");
    submit_prompt(&mut app, &transport).expect("submit");

    let notice = app.notice_text().expect("unknown-command notice");
    assert!(
        notice.contains("Unknown command: /no-such-command"),
        "{notice}"
    );
    assert!(!app.is_turn_active());
    assert!(req_rx.try_recv().is_err());
}

#[test]
fn slash_picker_lists_custom_commands() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let mut command = custom("/fix-lint", "Fix lint errors.");
    command.argument_hint = Some("[path]".to_string());
    command.allowed_tools = vec!["Read".to_string(), "Bash(git:*)".to_string()];
    command.agent = Some("build".to_string());
    app.custom_commands = vec![command];

    apply_action(&mut app, &transport, Action::Insert('/')).expect("insert slash");
    let menu = app.composer_menu.as_ref().expect("slash menu mounted");
    assert_eq!(menu.kind, ComposerMenuKind::SlashCommand);
    let items = menu.picker.filtered_items();
    let item = items
        .iter()
        .find(|item| item.id == "/fix-lint")
        .expect("custom command appears in the slash picker");
    assert_eq!(item.badge.as_deref(), Some("Custom"));
    let detail = item.detail.as_deref().unwrap_or("");
    assert!(detail.contains("custom"), "{detail}");
    assert!(detail.contains("args: [path]"), "{detail}");
    assert!(detail.contains("agent: build"), "{detail}");
    assert!(detail.contains("tools: 2"), "{detail}");
}

#[test]
fn help_lists_custom_commands() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let mut command = custom("/fix-lint", "Fix lint errors.");
    command.argument_hint = Some("[path]".to_string());
    command.model = Some("anthropic/claude-3-5-sonnet-20241022".to_string());
    command.disable_model_invocation = true;
    app.custom_commands = vec![command];

    assert!(run_command(&mut app, &transport, "/help")
        .expect("help")
        .is_none());
    let help = visible_help(&app);
    assert!(
        help.contains("Custom commands (.burin/.opencode/.claude commands):"),
        "{help}"
    );
    assert!(help.contains("/fix-lint"), "{help}");
    assert!(help.contains("/fix-lint [path]"), "{help}");
    assert!(help.contains("[project;"), "{help}");
    assert!(
        help.contains("model: anthropic/claude-3-5-sonnet-20241022"),
        "{help}"
    );
    assert!(help.contains("manual-only"), "{help}");
}

#[test]
fn help_query_filters_custom_commands() {
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    let mut lint = custom("/fix-lint", "Fix lint errors.");
    lint.argument_hint = Some("[path]".to_string());
    app.custom_commands = vec![lint, custom("/ship-pr", "Prepare a pull request.")];

    assert!(run_command(&mut app, &transport, "/help fix")
        .expect("help")
        .is_none());
    let help = visible_help(&app);
    assert!(help.contains("Custom commands matching \"fix\""), "{help}");
    assert!(help.contains("/fix-lint [path]"), "{help}");
    assert!(!help.contains("/ship-pr"), "{help}");

    assert!(run_command(&mut app, &transport, "/help /ship-pr")
        .expect("help")
        .is_none());
    let slash_name_help = visible_help(&app);
    assert!(slash_name_help.contains("/ship-pr"), "{slash_name_help}");
    assert!(!slash_name_help.contains("/fix-lint"), "{slash_name_help}");
}

#[test]
fn load_custom_commands_reads_project_files_and_reports_collisions() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let commands_dir = dir.path().join(".burin").join("commands");
    std::fs::create_dir_all(&commands_dir).unwrap();
    std::fs::write(
        commands_dir.join("triage.md"),
        "---\ndescription: Triage bugs\n---\nTriage $ARGUMENTS now.\n",
    )
    .unwrap();
    // Collides with the builtin /help: skipped with a notice.
    std::fs::write(commands_dir.join("help.md"), "Shadowed.\n").unwrap();
    let opencode_commands_dir = dir.path().join(".opencode").join("commands");
    std::fs::create_dir_all(&opencode_commands_dir).unwrap();
    std::fs::write(
        opencode_commands_dir.join("audit.md"),
        "---\ndescription: Audit current diff\nargument-hint: [path]\nagent: build\nmodel: anthropic/claude-3-5-sonnet-20241022\nsubtask: true\nallowed-tools: Read, Bash(git:*)\ndisable-model-invocation: true\n---\nAudit $ARGUMENTS.\n",
    )
    .unwrap();
    std::fs::write(
        dir.path().join("opencode.jsonc"),
        r#"{
          "command": {
            "config-review": {
              "template": "Review configured target $1.",
              "description": "Review from config",
              "agent": "plan",
            },
          },
        }"#,
    )
    .unwrap();

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.load_custom_commands();

    let triage = app
        .custom_commands
        .iter()
        .find(|command| command.name == "/triage")
        .expect("project command loaded");
    assert_eq!(triage.summary, "Triage bugs");
    assert!(
        !app.custom_commands
            .iter()
            .any(|command| command.name == "/help"),
        "builtin collision must not load"
    );
    assert!(
        app.notice_text().is_none(),
        "collision diagnostics should stay out of the default notice lane"
    );
    assert!(
        app.startup_diagnostics
            .iter()
            .any(|notice| notice.contains("/help")),
        "collision should be available through diagnostics: {:?}",
        app.startup_diagnostics
    );
    let audit = app
        .custom_commands
        .iter()
        .find(|command| command.name == "/audit")
        .expect("opencode command loaded");
    assert_eq!(audit.summary, "Audit current diff");
    assert_eq!(audit.template, "Audit $ARGUMENTS.");
    assert_eq!(audit.argument_hint.as_deref(), Some("[path]"));
    assert_eq!(audit.agent.as_deref(), Some("build"));
    assert_eq!(
        audit.model.as_deref(),
        Some("anthropic/claude-3-5-sonnet-20241022")
    );
    assert_eq!(audit.subtask, Some(true));
    assert_eq!(audit.allowed_tools, vec!["Read", "Bash(git:*)"]);
    assert!(audit.disable_model_invocation);
    let config_review = app
        .custom_commands
        .iter()
        .find(|command| command.name == "/config-review")
        .expect("opencode config command loaded");
    assert_eq!(config_review.summary, "Review from config");
    assert_eq!(config_review.template, "Review configured target $1.");
    assert_eq!(config_review.source, CustomCommandSource::OpenCodeConfig);
    assert_eq!(config_review.agent.as_deref(), Some("plan"));
}
