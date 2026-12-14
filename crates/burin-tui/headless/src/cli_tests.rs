//! Argument-parsing tests for [`super`].
//!
//! Extracted from `cli.rs` so the parser and its tests each stay under the
//! 1500-line cap the Rust file-length ratchet enforces on every file.

use super::*;
use crate::cli_agent::approve_long_help;
use burin_tui_permissions::permission_policy::approval_rung_names;
use clap::CommandFactory;
use std::collections::BTreeSet;

#[test]
fn clap_definition_is_valid() {
    Cli::command().debug_assert();
}

#[test]
fn issue_trigger_is_explicit_and_excludes_other_context_sources() {
    let cli = parse(&[
        "agent",
        "--from-issue",
        "owner/repo#123",
        "--task",
        "Fix it",
    ]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent")
    };
    assert_eq!(args.from_issue.as_deref(), Some("owner/repo#123"));
    assert_eq!(args.task.as_deref(), Some("Fix it"));
    for other in ["--from-pr", "--from-diff"] {
        assert!(Cli::try_parse_from([
            "burin headless",
            "agent",
            "--from-issue",
            "123",
            other,
            "source"
        ])
        .is_err());
    }
}

/// The `--approve` inventory comes from the same ladder as validation.
#[test]
fn approve_help_lists_every_rung() {
    let help = approve_long_help();
    for name in approval_rung_names() {
        assert!(
            help.contains(name),
            "{name} is on the ladder and must be listed"
        );
    }
    assert!(
        !help.contains("requires harn") && !help.contains("0.10."),
        "help must not point at a Harn version nothing reads; got {help}"
    );
    let rendered = Cli::command()
        .find_subcommand_mut("agent")
        .expect("agent subcommand")
        .render_long_help()
        .to_string();
    assert!(
        !rendered.contains("Not available in this build"),
        "{rendered}"
    );
}

#[test]
fn inventory_names_are_unique() {
    let mut names: Vec<&str> = SUBCOMMANDS.iter().map(|entry| entry.name).collect();
    names.sort_unstable();
    names.dedup();
    assert_eq!(
        names.len(),
        SUBCOMMANDS.len(),
        "duplicate subcommand name in SUBCOMMANDS"
    );
}

fn parse(args: &[&str]) -> Cli {
    let mut argv = vec!["burin headless"];
    argv.extend_from_slice(args);
    Cli::try_parse_from(argv).expect("parse")
}

#[test]
fn parses_every_subcommand() {
    // One representative invocation per subcommand: every name must parse.
    let invocations: &[&[&str]] = &[
        &["help"],
        &["version"],
        &["echo", "hi"],
        &["agent", "do a thing"],
        &["checkpoint", "list"],
        &["attach", "status"],
        &["agents", "list"],
        &["approvals", "list"],
        &["check"],
        &["commands"],
        &["channels", "list"],
        &["context"],
        &["diagnose"],
        &["env", "scan"],
        &["eval", "fixture"],
        &["gui", "open"],
        &["keys", "list"],
        &["import", "claude"],
        &["import-pack", "fixture.harnpack", "--allow-unsigned"],
        &["learn", "list"],
        &["librarian", "list"],
        &["memory", "list"],
        &["merge-captain", "sweep"],
        &["path-metadata", "entries"],
        &["permissions", "list"],
        &["persona", "list"],
        &["preflight"],
        &["plan-review", "--title", "Ship"],
        &["pr-monitor", "123"],
        &["triage", "--feed", "triage.json"],
        &["repo-hud"],
        &["repl"],
        &["sandbox", "probe", "--path", "/tmp"],
        &["scan"],
        &["resolve-model", "--model", "openai/gpt-5.6-luna"],
        &["serve"],
        &[
            "session",
            "status",
            "session-id",
            "--acp-url",
            "ws://127.0.0.1:8789/acp",
        ],
        &["sessions", "list"],
        &["setup"],
        &["status"],
        &["subagents", "list"],
        &["teardown"],
        &["workflow", "supervisor", "status", "fixture-run"],
    ];
    // Check the inventory against these invocations by NAME, not by count.
    // A count only proves the two lists are the same length: an invocation
    // list that repeats one subcommand and omits another has the right
    // length and no coverage. Comparing names also says *which* subcommand
    // is uncovered, instead of "41 != 42".
    let covered: BTreeSet<&str> = invocations.iter().map(|inv| inv[0]).collect();
    let inventory: BTreeSet<&str> = SUBCOMMANDS.iter().map(|entry| entry.name).collect();
    assert_eq!(
        inventory.difference(&covered).collect::<Vec<_>>(),
        Vec::<&&str>::new(),
        "subcommand in SUBCOMMANDS with no parse invocation here"
    );
    assert_eq!(
        covered.difference(&inventory).collect::<Vec<_>>(),
        Vec::<&&str>::new(),
        "parse invocation for a subcommand that is not in SUBCOMMANDS"
    );

    // `parse` expects success, so parsing each invocation is the assertion.
    for inv in invocations {
        parse(inv);
    }
}

/// The probe's two request shapes: one command with its paths, or a batch
/// on `--input`. Mixing them would leave one of them silently unrun.
#[test]
fn sandbox_probe_takes_one_command_or_a_batch_but_not_both() {
    let cli = parse(&[
        "sandbox",
        "probe",
        "--sandbox-profile",
        "worktree",
        "--path",
        "/opt/tool",
        "--",
        "python3",
        "-m",
        "pytest",
    ]);
    let Command::Sandbox(SandboxArgs {
        action: SandboxAction::Probe(probe),
    }) = cli.command
    else {
        panic!("expected sandbox probe");
    };
    assert_eq!(probe.sandbox_profile.as_deref(), Some("worktree"));
    assert_eq!(probe.paths, ["/opt/tool"]);
    assert_eq!(probe.command, ["python3", "-m", "pytest"]);
    assert!(Cli::try_parse_from([
        "burin headless",
        "sandbox",
        "probe",
        "--input",
        "-",
        "--path",
        "/opt/tool"
    ])
    .is_err());
}

#[test]
fn no_argument_commands_reject_undocumented_flags_and_positionals() {
    for name in ["check", "commands", "diagnose", "scan"] {
        for unexpected in ["--invented-flag", "unexpected"] {
            let result = Cli::try_parse_from(["burin headless", name, unexpected]);
            assert!(
                result.is_err(),
                "{name} accepted {unexpected} through a catch-all argument"
            );
        }
    }
}

#[test]
fn read_only_output_commands_accept_only_declared_formats() {
    for name in ["context", "status"] {
        for (flag, expected) in [("--json", vec!["--json"]), ("--jsonl", vec!["--jsonl"])] {
            let parsed = parse(&[name, flag]);
            let output = match parsed.command {
                Command::Context(args) | Command::Status(args) => args.to_argv(),
                _ => panic!("unexpected command"),
            };
            assert_eq!(output, expected);
        }
        let parsed = parse(&[name, "--output", "jsonl"]);
        let output = match parsed.command {
            Command::Context(args) | Command::Status(args) => args.to_argv(),
            _ => panic!("unexpected command"),
        };
        assert_eq!(output, ["--output", "jsonl"]);

        for unexpected in ["--invented-flag", "unexpected"] {
            assert!(
                Cli::try_parse_from(["burin headless", name, unexpected]).is_err(),
                "{name} accepted {unexpected} through a catch-all argument"
            );
        }
        assert!(Cli::try_parse_from(["burin headless", name, "--output", "xml"]).is_err());
    }
}

#[test]
fn explicit_forwarding_commands_refuse_undocumented_flags() {
    for args in [
        vec!["import-pack", "fixture.harnpack", "--invented-flag"],
        vec!["pr-monitor", "#123", "--invented-flag"],
        vec!["repl", "--invented-flag"],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "{} accepted an undocumented flag",
            args[0]
        );
    }
    assert!(Cli::try_parse_from([
        "burin headless",
        "import-pack",
        "fixture.harnpack",
        "--allow-unsigned",
        "--remember-unsigned"
    ])
    .is_err());
}

#[test]
fn unserved_commands_keep_their_typed_refusal_boundary() {
    for name in ["eval", "teardown"] {
        parse(&[name]);
        assert!(
            Cli::try_parse_from(["burin headless", name, "--invented-flag"]).is_err(),
            "{name} accepted an undocumented flag"
        );
    }
    parse(&["eval", "fixture"]);
    assert!(Cli::try_parse_from(["burin headless", "eval", "fixture", "extra"]).is_err());
}

#[test]
fn approvals_parse_only_list_and_targeted_revoke() {
    for args in [
        &["approvals"][..],
        &["approvals", "list"][..],
        &["approvals", "help"][..],
        &["approvals", "ls"][..],
        &["approvals", "revoke", "rule-1"][..],
        &["approvals", "remove", "rule-1"][..],
    ] {
        let parsed = parse(args);
        assert!(matches!(parsed.command, Command::Approvals(_)));
    }
    for args in [
        &["approvals", "revoke"][..],
        &["approvals", "list", "extra"][..],
        &["approvals", "--made-up"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid approvals invocation: {args:?}"
        );
    }
}

#[test]
fn import_declares_its_source_and_only_supported_flag() {
    let parsed = parse(&["import", "opencode", "--dry-run"]);
    let Command::Import(args) = parsed.command else {
        panic!("expected import command");
    };
    assert_eq!(args.to_passthrough().args, ["opencode", "--dry-run"]);
    for args in [
        &["import"][..],
        &["import", "opencode", "--fake"][..],
        &["import", "opencode", "extra"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid import invocation: {args:?}"
        );
    }
}

#[test]
fn repo_hud_preview_flags_are_typed() {
    let parsed = parse(&[
        "repo-hud",
        "preview",
        "src",
        "--level",
        "path_scoped",
        "--entry-limit",
        "8",
        "--line-budget",
        "220",
    ]);
    let Command::RepoHud(args) = parsed.command else {
        panic!("expected repo-hud command");
    };
    assert_eq!(
        args.to_passthrough().args,
        [
            "preview",
            "src",
            "--level",
            "path_scoped",
            "--entry-limit",
            "8",
            "--line-budget",
            "220"
        ]
    );
    for args in [
        &["repo-hud", "--unknown"][..],
        &["repo-hud", "preview", "src", "extra"][..],
        &["repo-hud", "preview", "--level", "unknown"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid repo-hud invocation: {args:?}"
        );
    }
}

#[test]
fn learn_actions_and_output_flags_are_typed() {
    for args in [
        &["learn"][..],
        &["learn", "list", "--json"][..],
        &["learn", "curate", "--output", "text"][..],
        &["learn", "accept", "skill-1"][..],
        &["learn", "reject", "skill-1"][..],
        &["learn", "on"][..],
        &["learn", "off"][..],
    ] {
        parse(args);
    }
    for args in [
        &["learn", "accept"][..],
        &["learn", "list", "extra"][..],
        &["learn", "--invented"][..],
        &["learn", "--output", "xml"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid learn invocation: {args:?}"
        );
    }
}

#[test]
fn memory_actions_forward_typed_argv() {
    for (args, expected) in [
        (&["memory"][..], &["list"][..]),
        (
            &["memory", "list", "--scope", "project", "--json"][..],
            &["list", "--scope", "project", "--json"][..],
        ),
        (
            &["memory", "add", "--pin", "Use", "tabs"][..],
            &["add", "--pin", "Use", "tabs"][..],
        ),
        (
            &["memory", "forget", "learned-command-test"][..],
            &["forget", "learned-command-test"][..],
        ),
    ] {
        let Command::Memory(memory) = parse(args).command else {
            panic!("{args:?} did not parse as memory");
        };
        assert_eq!(memory.to_passthrough().args, expected, "{args:?}");
    }
    for args in [
        &["memory", "forget"][..],
        &["memory", "add"][..],
        &["memory", "list", "--scope", "galaxy"][..],
        &["memory", "prompt"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid memory invocation: {args:?}"
        );
    }
}

#[test]
fn librarian_actions_require_targets_where_needed() {
    for args in [
        &["librarian"][..],
        &["librarian", "refresh", "--json"][..],
        &["librarian", "accept", "candidate-1"][..],
        &["librarian", "opt-out", "candidate-1"][..],
        &["librarian", "opt-in", "candidate-1"][..],
        &["librarian", "wipe"][..],
    ] {
        parse(args);
    }
    for args in [
        &["librarian", "accept"][..],
        &["librarian", "opt-in"][..],
        &["librarian", "--invented"][..],
        &["librarian", "export", "extra"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid librarian invocation: {args:?}"
        );
    }
}

#[test]
fn keys_set_requires_a_named_environment_source() {
    let parsed = parse(&[
        "keys",
        "set",
        "openai",
        "--from-env",
        "OPENAI_API_KEY",
        "--json",
    ]);
    let Command::Keys(args) = parsed.command else {
        panic!("expected keys command");
    };
    assert_eq!(
        args.to_passthrough().args,
        ["set", "openai", "--from-env", "OPENAI_API_KEY", "--json"]
    );
    for args in [
        &["keys", "set", "openai"][..],
        &["keys", "get"][..],
        &["keys", "delete"][..],
        &["keys", "set", "openai", "--value", "secret"][..],
        &["keys", "--unknown"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid keys invocation: {args:?}"
        );
    }
}

#[test]
fn channels_actions_limit_flags_to_their_owner() {
    for args in [
        &["channels"][..],
        &[
            "channels",
            "list",
            "--limit",
            "20",
            "--session",
            "session-1",
        ][..],
        &["channels", "show", "event-1", "--json"][..],
        &["channels", "emit", "build", "--payload", "{}"][..],
    ] {
        parse(args);
    }
    for args in [
        &["channels", "emit", "build"][..],
        &["channels", "inspect"][..],
        &["channels", "inspect", "event-1", "--limit", "3"][..],
        &["channels", "--invented"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid channels invocation: {args:?}"
        );
    }
}

#[test]
fn subagents_control_flags_stay_with_their_action() {
    for args in [
        &["subagents"][..],
        &[
            "subagents",
            "list",
            "--status",
            "suspended",
            "--session",
            "s-1",
        ][..],
        &["subagents", "pause", "worker-1", "--reason", "review"][..],
        &["subagents", "resume", "worker-1", "--input", "continue"][..],
        &["subagents", "stop", "worker-1", "--hard"][..],
        &["subagents", "inspect", "worker-1"][..],
    ] {
        parse(args);
    }
    for args in [
        &["subagents", "resume"][..],
        &["subagents", "list", "--hard"][..],
        &["subagents", "inspect", "worker-1", "--reason", "why"][..],
        &["subagents", "--invented"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid subagents invocation: {args:?}"
        );
    }
}

#[test]
fn serve_declares_network_and_auth_controls() {
    let parsed = parse(&[
        "serve",
        "--transport",
        "acp-websocket",
        "--bind",
        "127.0.0.1:8789",
        "--dry-run",
    ]);
    let Command::Serve(args) = parsed.command else {
        panic!("expected serve command");
    };
    assert_eq!(
        args.to_passthrough().args,
        [
            "--bind",
            "127.0.0.1:8789",
            "--transport",
            "acp-websocket",
            "--dry-run"
        ]
    );
    for args in [
        &["serve", "--invented"][..],
        &["serve", "--transport", "unknown"][..],
        &["serve", "unexpected"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid serve invocation: {args:?}"
        );
    }
}

#[test]
fn attach_declares_task_controls() {
    let parsed = parse(&[
        "attach",
        "https://example.invalid",
        "--task",
        "smoke",
        "--wait",
        "--timeout-ms",
        "250",
    ]);
    let Command::Attach(args) = parsed.command else {
        panic!("expected attach command");
    };
    assert_eq!(
        args.to_passthrough().args,
        [
            "https://example.invalid",
            "--task",
            "smoke",
            "--timeout-ms",
            "250",
            "--wait"
        ]
    );
    for args in [
        &["attach", "--invented"][..],
        &["attach", "--task"][..],
        &["attach", "https://example.invalid", "extra"][..],
        &["attach", "--hosted"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid attach invocation: {args:?}"
        );
    }
}

#[test]
fn gui_handoff_location_and_selection_flags_are_typed() {
    let parsed = parse(&[
        "gui",
        "open",
        "src/main.rs",
        "--line",
        "4",
        "--column",
        "2",
        "--session",
        "s-1",
    ]);
    let Command::Gui(args) = parsed.command else {
        panic!("expected gui command");
    };
    assert_eq!(
        args.to_passthrough().args,
        [
            "open",
            "src/main.rs",
            "--session",
            "s-1",
            "--line",
            "4",
            "--column",
            "2"
        ]
    );
    for args in [
        &["gui", "--made-up"][..],
        &["gui", "open", "one", "two"][..],
        &["gui", "--line", "not-a-number"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid gui invocation: {args:?}"
        );
    }
}

#[test]
fn permissions_actions_expose_only_owned_flags() {
    for args in [
        &["permissions"][..],
        &["permissions", "list", "--layer", "workspace"][..],
        &[
            "permissions",
            "add",
            "deny",
            "--tool",
            "edit",
            "--path",
            "src/main.rs",
        ][..],
        &["permissions", "remove", "rule-1"][..],
        &["permissions", "remove", "rule-1", "--layer", "user"][..],
        &["permissions", "explain", "--tool", "edit"][..],
        &[
            "permissions",
            "explain",
            "--tool-kind",
            "builtin",
            "--side-effect",
            "read_only",
        ][..],
        &["permissions", "trust", "--list"][..],
        &["permissions", "trust", "--untrust"][..],
        &["permissions", "validate"][..],
        &["permissions", "trust", "--show"][..],
        &["permissions", "import-opencode", "--dry-run"][..],
        &[
            "permissions",
            "import-opencode",
            "--dry-run",
            "--layer",
            "user",
        ][..],
    ] {
        parse(args);
    }
    for args in [
        &["permissions", "add", "grant", "--tool", "edit"][..],
        &["permissions", "remove"][..],
        &["permissions", "remove", "rule-1", "--layer", "invented"][..],
        &["permissions", "trust", "--revoke", "--forget"][..],
        &["permissions", "validate", "--tool", "edit"][..],
        &["permissions", "--invented"][..],
    ] {
        assert!(
            Cli::try_parse_from(std::iter::once("burin headless").chain(args.iter().copied()))
                .is_err(),
            "accepted invalid permissions invocation: {args:?}"
        );
    }
}

#[test]
fn parses_version_flags_as_version_command() {
    for args in [&["--version"][..], &["-V"][..]] {
        let cli = parse(args);
        assert!(matches!(cli.command, Command::Version));
    }
}

#[test]
fn agent_core_flags_parse() {
    let cli = parse(&[
        "agent",
        "--assistant",
        "--model",
        "or-gemini-flash",
        "--mode",
        "plan",
        "--approve",
        "auto",
        "--trust-workspace",
        "--timeout",
        "30",
        "--no-web",
        "--thinking",
        "--effort",
        "xhigh",
        "--dry-run",
        "--checkpoint",
        "--from-pr",
        "https://github.com/example-org/example-repo/pull/3217",
        "--trigger-comment",
        "@burin please fix CI",
        "--pr-context-max-diff-bytes",
        "8192",
        "refactor",
        "the",
        "thing",
    ]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert!(args.assistant);
    assert_eq!(args.model.as_deref(), Some("or-gemini-flash"));
    assert_eq!(args.mode, "plan");
    assert_eq!(args.approve.as_deref(), Some("auto"));
    assert_eq!(args.timeout, Some(30));
    assert!(args.no_web && args.thinking && args.dry_run);
    assert_eq!(args.effort, Some(ReasoningEffort::Xhigh));
    assert!(args.checkpoint);
    assert_eq!(
        args.from_pr.as_deref(),
        Some("https://github.com/example-org/example-repo/pull/3217")
    );
    assert_eq!(
        args.trigger_comment.as_deref(),
        Some("@burin please fix CI")
    );
    assert_eq!(args.pr_context_max_diff_bytes, 8192);
    assert_eq!(args.rest, vec!["refactor", "the", "thing"]);
}

/// bc#7536: the acknowledgement is one global posture, so every
/// permission-evaluating subcommand can be asked the same question. Before
/// it moved, only `agent` accepted the flag and `permissions explain`
/// answered for a workspace nobody had acknowledged.
#[test]
fn workspace_trust_acknowledgement_is_explicit_and_global() {
    assert!(!parse(&["agent", "inspect"]).trust_workspace);
    assert!(parse(&["agent", "--trust-workspace", "edit"]).trust_workspace);

    assert!(!parse(&["permissions", "explain", "--tool", "edit"]).trust_workspace);
    assert!(
        parse(&[
            "permissions",
            "--trust-workspace",
            "explain",
            "--tool",
            "edit",
        ])
        .trust_workspace,
        "the permissions surface must accept the same posture the agent does"
    );
}

#[test]
fn agent_reasoning_effort_rejects_unknown_values_at_the_cli_boundary() {
    let error = Cli::try_parse_from(["burin headless", "agent", "--effort", "extreme", "audit"])
        .expect_err("unknown effort must fail before the run starts");

    assert!(error.to_string().contains("invalid value 'extreme'"));
}

#[test]
fn agent_llm_mock_flags_parse() {
    let cli = parse(&["agent", "--llm-mock", "fixture.jsonl", "refactor"]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert_eq!(args.llm_mock.as_deref(), Some("fixture.jsonl"));
    assert_eq!(args.llm_mock_record, None);
    assert!(!args.require_tool_call_events);
    assert_eq!(args.rest, vec!["refactor"]);

    let cli = parse(&[
        "agent",
        "--llm-mock-record",
        "recorded.jsonl",
        "--require-tool-call-events",
        "refactor",
    ]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert_eq!(args.llm_mock, None);
    assert_eq!(args.llm_mock_record.as_deref(), Some("recorded.jsonl"));
    assert!(args.require_tool_call_events);
}

#[test]
fn plan_review_flags_parse() {
    let cli = parse(&[
        "plan-review",
        "--title",
        "Ship it",
        "--file",
        "plan.md",
        "--model",
        "qwen3-coder",
        "--reviewer-model",
        "MiniMax-M2",
        "--reviewer-provider",
        "minimax",
    ]);
    let Command::PlanReview(args) = cli.command else {
        panic!("expected plan-review");
    };
    assert_eq!(args.title.as_deref(), Some("Ship it"));
    assert_eq!(args.file.as_deref(), Some("plan.md"));
    assert_eq!(args.model.as_deref(), Some("qwen3-coder"));
    assert_eq!(args.reviewer_model.as_deref(), Some("MiniMax-M2"));
    assert_eq!(args.reviewer_provider.as_deref(), Some("minimax"));
}

/// Approval mode and confinement are separate questions, and this asserts
/// they stay separate.
///
/// `--approve auto` says who answers permission prompts. It must NOT imply
/// an unconfined sandbox: an operator who wants an unattended run is not
/// thereby asking for the OS to stop confining the process. Collapsing the
/// two would make "run this unattended" silently mean "run this with my
/// full authority", which is the kind of implication nobody reads in a
/// flag name. The same holds for whatever the TUI eventually calls yolo /
/// allow-all: that wiring is a separate, explicit decision.
#[test]
fn approval_mode_does_not_imply_an_unconfined_sandbox() {
    let cli = parse(&["agent", "--task", "t", "--approve", "auto"]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert_eq!(args.approve.as_deref(), Some("auto"));
    assert_eq!(
        args.sandbox_profile, None,
        "--approve must not populate the sandbox profile"
    );

    let (profile, source) =
        burin_tui_engine::resolve_sandbox_profile(args.sandbox_profile.as_deref(), None)
            .expect("resolve");
    assert!(
        profile.confines(),
        "an --approve auto run with no explicit profile must still be confined"
    );
    assert_eq!(source, burin_tui_engine::SandboxProfileSource::Default);
}

/// The flag is parsed and resolved through the engine seam that owns the
/// policy.
#[test]
fn the_sandbox_profile_flag_is_carried_to_the_agent_command() {
    let cli = parse(&["agent", "--task", "t", "--sandbox-profile", "unrestricted"]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert_eq!(args.sandbox_profile.as_deref(), Some("unrestricted"));

    let (profile, source) =
        burin_tui_engine::resolve_sandbox_profile(args.sandbox_profile.as_deref(), None)
            .expect("the pinned runtime honors this request");
    assert!(!profile.confines());
    assert_eq!(source, burin_tui_engine::SandboxProfileSource::CommandLine);

    // Control: the confined value parses and resolves through the same
    // path, so both allowed choices share one boundary.
    let cli = parse(&["agent", "--task", "t", "--sandbox-profile", "worktree"]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    let (profile, source) =
        burin_tui_engine::resolve_sandbox_profile(args.sandbox_profile.as_deref(), None)
            .expect("worktree resolves");
    assert!(profile.confines());
    assert_eq!(source, burin_tui_engine::SandboxProfileSource::CommandLine);
}

#[test]
fn agent_task_does_not_swallow_late_approve_flag() {
    let cli = parse(&["agent", "--task", "write tests", "--approve", "auto"]);
    let Command::Agent(args) = cli.command else {
        panic!("expected agent");
    };
    assert_eq!(args.task.as_deref(), Some("write tests"));
    assert_eq!(args.approve.as_deref(), Some("auto"));
    assert!(args.rest.is_empty());
}

#[test]
fn global_flags_parse_anywhere() {
    let cli = parse(&["--project", "/tmp/proj", "--print-json", "status"]);
    assert_eq!(cli.project.as_deref(), Some("/tmp/proj"));
    assert!(cli.print_json);
    assert!(matches!(cli.command, Command::Status(_)));
}

#[test]
fn sessions_inspect_target_parses() {
    let cli = parse(&["sessions", "inspect", "abcd1234"]);
    let Command::Sessions(args) = cli.command else {
        panic!("expected sessions");
    };
    assert_eq!(args.action, "inspect");
    assert_eq!(args.target.as_deref(), Some("abcd1234"));
}

#[test]
fn sessions_review_controls_parse_without_falling_into_raw_args() {
    let cli = parse(&[
        "sessions",
        "review",
        "abcd1234",
        "--events-db",
        ".harn/events.sqlite",
        "--rubric",
        "rubric.md",
        "--model",
        "openai/gpt-value",
    ]);
    let Command::Sessions(args) = cli.command else {
        panic!("expected sessions");
    };
    assert_eq!(args.action, "review");
    assert_eq!(args.target.as_deref(), Some("abcd1234"));
    assert_eq!(args.events_db.as_deref(), Some(".harn/events.sqlite"));
    assert_eq!(args.rubric.as_deref(), Some("rubric.md"));
    assert_eq!(args.model.as_deref(), Some("openai/gpt-value"));
    assert!(args.rest.is_empty());
}

#[test]
fn singular_session_actions_parse_into_rigid_variants() {
    let cli = parse(&[
        "session",
        "steer",
        "session-123",
        "--text",
        "use the typed adapter",
        "--acp-url",
        "ws://127.0.0.1:8789/acp",
    ]);
    let Command::Session(args) = cli.command else {
        panic!("expected singular session command");
    };
    let SessionAction::Steer(args) = args.action else {
        panic!("expected steer action");
    };
    assert_eq!(args.session_id, "session-123");
    assert_eq!(args.text, "use the typed adapter");
    assert_eq!(args.endpoint.timeout_ms, 30_000);
}

#[test]
fn a_session_endpoint_takes_one_address_and_its_own_credentials_and_deadline() {
    let cli = parse(&[
        "session",
        "start",
        "--task",
        "go",
        "--acp-url",
        "ws://127.0.0.1:8789/acp",
        "--api-key",
        "k",
        "--timeout-ms",
        "240000",
    ]);
    let Command::Session(args) = cli.command else {
        panic!("expected singular session command");
    };
    let SessionAction::Start(args) = args.action else {
        panic!("expected start action");
    };
    assert_eq!(args.endpoint.timeout_ms, 240_000);
    assert_eq!(args.endpoint.api_key.as_deref(), Some("k"));
    Cli::try_parse_from([
        "burin headless",
        "session",
        "start",
        "--task",
        "go",
        "--acp-url",
        "ws://127.0.0.1:8789/acp",
        "--control-socket",
        "/tmp/s",
    ])
    .expect_err("one address only");
    Cli::try_parse_from([
        "burin headless",
        "session",
        "start",
        "--task",
        "go",
        "--timeout-ms",
        "5",
    ])
    .expect_err("a deadline is not an address");
}

#[test]
fn session_start_requires_the_first_prompt() {
    let error = Cli::try_parse_from([
        "burin headless",
        "session",
        "start",
        "--acp-url",
        "ws://127.0.0.1:8789/acp",
    ])
    .expect_err("start without --task must fail at the typed boundary");
    assert!(error.to_string().contains("--task"), "{error}");
}

#[test]
fn path_metadata_set_parses() {
    let cli = parse(&[
        "path-metadata",
        "set",
        "src/foo.rs",
        "--namespace",
        "burin:enrichment",
        "--data",
        "{\"k\":1}",
    ]);
    let Command::PathMetadata(args) = cli.command else {
        panic!("expected path-metadata");
    };
    assert_eq!(args.action, "set");
    assert_eq!(args.path.as_deref(), Some("src/foo.rs"));
    assert_eq!(args.namespace.as_deref(), Some("burin:enrichment"));
    assert_eq!(args.data.as_deref(), Some("{\"k\":1}"));
}
