//! `burin-tui-headless` — the Rust port of the TS `tui/src/headless/*` surface.
//!
//! ## What changed vs the TS surface
//!
//! The TS headless surface wrapped every emit in an NDJSON *envelope*
//! (`tui/src/headless/envelope.ts`:
//! `{ schema_version, kind, subcommand, timestamp, payload }`) and streamed one
//! envelope per line. We **drop the envelope**: each subcommand is a plain
//!
//! ```text
//! fn(args) -> anyhow::Result<serde_json::Value>
//! ```
//!
//! returning its final result value directly, and a single top-level
//! [`runner::run`] serializes that value to stdout. With `--print-json` it
//! prints compact single-line JSON (script-friendly); without it, pretty JSON.
//! The old `kind: "error"` / `kind: "cancelled"` envelopes collapse into the
//! `Result::Err` channel + the exit-code mapping in [`runner`].
//!
//! ## Coverage
//!
//! All 34 dispatchable subcommands from the TS surface (the 32
//! `HEADLESS_SUBCOMMANDS` entries plus the special-cased help + version; the
//! epic prose's "35" is an off-by-one) are present in the clap tree ([`cli`]);
//! none are dropped, and none are stubbed. Self-contained ones (help, version,
//! echo, commands, status, env, sessions, diagnose, preflight, check) are fully
//! implemented in Rust; `agent` and `scan` drive the in-process harn engine via
//! [`burin_tui_engine`]; the local-agent-server `serve`/`attach` ports spawn
//! `harn serve api` + a `reqwest` HTTP client; and the heavy-subsystem ones
//! (merge-captain, persona, pr-monitor, librarian, import, eval, and the other
//! harn-CLI delegators) shell out to `harn` via [`subcommands`].

pub mod budget_attribution;
#[cfg(test)]
burin_tui_engine::process_guardian_test_fixture!();

pub mod cli;
mod cli_agent;
mod cli_checkpoints;
mod cli_forwarded;
mod cli_harn;
pub mod command_error;
pub mod completion_verdict;
pub mod control_asks;
pub mod control_events;
pub mod control_socket;
pub mod engine_driver;
mod interrupt;
pub mod local_server;
mod localized_help;
pub mod model_resolve;
pub mod mutation_coverage;
pub(crate) mod output;
pub mod reference;
pub mod runner;
pub mod session_goal_input;
mod studio_run;
pub mod subcommands;
pub mod surface_disposition;
mod terminal_outcome;

/// Parse an argv-style iterator (first element is the program/display name) as
/// the headless CLI and run it to completion, returning the process exit code.
///
/// This is the single entry point the interactive `burin` binary reuses for its
/// `burin headless ...` subcommand, so the CLI and every script share one
/// implementation instead of a separate `burin-headless` binary. Parse failures
/// remain JSON on `--print-json`, while help and plain-text invocations use
/// clap's normal output and exit status.
pub fn run_from_args<I, T>(args: I) -> i32
where
    I: IntoIterator<Item = T>,
    T: Into<std::ffi::OsString>,
{
    use clap::FromArgMatches;
    // Before anything resolves a pipeline. An explicit pin that cannot serve a
    // run used to be accepted here and die later inside a prompt, three times
    // in sequence, while the run envelope reported the pin as taken (bc#8954).
    // Refusing at the entry point is what makes that impossible rather than
    // merely reported.
    if let Err(refusal) = burin_tui_util::paths::check_pinned_pipeline_dir() {
        eprintln!("{}", refusal.message());
        return 2;
    }
    let normalized = normalize_global_flags(args);
    let print_json = normalized
        .iter()
        .skip(1)
        .take_while(|arg| arg.as_os_str() != "--")
        .any(|arg| arg.as_os_str() == "--print-json");
    let launch_flags = burin_feature_flags::FeatureFlags::new();
    let command =
        cli::Cli::command_with_visibility(|surface| launch_flags.is_surface_visible(surface));
    let command = if print_json {
        command
    } else {
        localized_help::project(command)
    };
    let parsed = command
        .try_get_matches_from(normalized)
        .and_then(|matches| {
            if let Some(name) = matches.subcommand_name() {
                if let Some(surface) =
                    burin_feature_flags::LaunchSurface::owning_headless_command(name)
                {
                    if !launch_flags.is_surface_visible(surface) {
                        return Err(clap::Error::raw(
                            clap::error::ErrorKind::InvalidValue,
                            format!("{name} is not enabled in this build"),
                        ));
                    }
                }
            }
            let parsed = cli::Cli::from_arg_matches(&matches)?;
            Ok(parsed)
        });
    match parsed {
        Ok(cli) => runner::run(cli),
        Err(error) => {
            let code = error.exit_code();
            if print_json && error.use_stderr() {
                output::print_value(
                    &serde_json::json!({"error": error.to_string().trim()}),
                    true,
                );
            } else if let Err(print_error) = error.print() {
                eprintln!("Could not display headless usage: {print_error}");
            }
            code
        }
    }
}

// Permissive trailing-argument commands consume unknown flags before clap can
// apply its global setting, so a global written after the subcommand is
// swallowed as command data and silently ignored — while `--help` keeps
// advertising it (burin#6434). Lift every global to the front at the CLI
// boundary; `--` still marks the rest as command data.
//
// `--project`/`-p` takes a value, so lifting the flag must lift the value with
// it. `--project=<v>` is one argument and needs no lookahead.
fn normalize_global_flags<I, T>(args: I) -> Vec<std::ffi::OsString>
where
    I: IntoIterator<Item = T>,
    T: Into<std::ffi::OsString>,
{
    let mut args = args.into_iter().map(Into::into).peekable();
    let Some(program) = args.next() else {
        return Vec::new();
    };
    let mut globals = Vec::new();
    let mut positionals = Vec::new();
    let mut after_separator = false;
    while let Some(argument) = args.next() {
        if argument == "--" {
            after_separator = true;
        }
        if after_separator {
            positionals.push(argument);
            continue;
        }
        if argument == "--print-json" {
            globals.push(argument);
        } else if argument == "--project" || argument == "-p" {
            globals.push(argument);
            // A trailing `--project` with no value is left for clap to reject
            // with its own message rather than silently dropped here.
            if let Some(value) = args.peek() {
                if value != "--" {
                    globals.push(args.next().expect("peeked value"));
                }
            }
        } else if argument.to_string_lossy().starts_with("--project=") {
            globals.push(argument);
        } else {
            positionals.push(argument);
        }
    }
    std::iter::once(program)
        .chain(globals)
        .chain(positionals)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn print_json_remains_global_after_trailing_env_arguments() {
        let args =
            normalize_global_flags(["burin headless", "env", "sync", "show", "--print-json"]);

        let cli = cli::Cli::try_parse_from(args).expect("parse headless args");

        assert!(cli.print_json);
        let cli::Command::Env(env) = cli.command else {
            panic!("expected env");
        };
        assert_eq!(env.action, "sync");
        assert_eq!(env.rest, vec!["show"]);
    }

    #[test]
    fn separator_keeps_print_json_as_command_data() {
        let args = normalize_global_flags(["burin headless", "env", "sync", "--", "--print-json"]);

        assert_eq!(
            args,
            ["burin headless", "env", "sync", "--", "--print-json"].map(std::ffi::OsString::from)
        );
    }

    /// burin#6434: `--project` is advertised as a global by `--help`, but a
    /// permissive trailing-argument subcommand swallowed it as command data, so
    /// the run silently used the CWD instead of the named root.
    #[test]
    fn project_remains_global_after_trailing_env_arguments() {
        let args = normalize_global_flags([
            "burin headless",
            "env",
            "sync",
            "show",
            "--project",
            "/tmp/proj",
        ]);

        let cli = cli::Cli::try_parse_from(args).expect("parse headless args");

        assert_eq!(cli.project.as_deref(), Some("/tmp/proj"));
        let cli::Command::Env(env) = cli.command else {
            panic!("expected env");
        };
        assert_eq!(env.action, "sync");
        assert_eq!(env.rest, vec!["show"], "the value must not stay behind");
    }

    /// Position matters: the swallowing starts once a trailing positional has
    /// been consumed, so each of these places the flag *after* `show`, which is
    /// where the bug actually bites. Placed before `show` they parse correctly
    /// even without the lift, and would assert nothing about this fix.
    #[test]
    fn short_project_flag_lifts_its_value_too() {
        let args =
            normalize_global_flags(["burin headless", "env", "sync", "show", "-p", "/tmp/proj"]);

        let cli = cli::Cli::try_parse_from(args).expect("parse headless args");

        assert_eq!(cli.project.as_deref(), Some("/tmp/proj"));
        let cli::Command::Env(env) = cli.command else {
            panic!("expected env");
        };
        assert_eq!(env.rest, vec!["show"], "the value must not stay behind");
    }

    #[test]
    fn equals_form_project_flag_is_lifted_whole() {
        let args = normalize_global_flags([
            "burin headless",
            "env",
            "sync",
            "show",
            "--project=/tmp/proj",
        ]);

        let cli = cli::Cli::try_parse_from(args).expect("parse headless args");

        assert_eq!(cli.project.as_deref(), Some("/tmp/proj"));
        let cli::Command::Env(env) = cli.command else {
            panic!("expected env");
        };
        assert_eq!(env.rest, vec!["show"]);
    }

    /// The separator must keep protecting command data, including the value of
    /// a flag that looks global.
    #[test]
    fn separator_keeps_project_as_command_data() {
        let args =
            normalize_global_flags(["burin headless", "env", "sync", "--", "--project", "/tmp/x"]);

        assert_eq!(
            args,
            ["burin headless", "env", "sync", "--", "--project", "/tmp/x"]
                .map(std::ffi::OsString::from)
        );
    }

    /// A `--project` written immediately before the separator must not steal
    /// `--` as its value; clap owns the missing-value error.
    #[test]
    fn project_does_not_consume_the_separator_as_its_value() {
        let args = normalize_global_flags(["burin headless", "env", "sync", "--project", "--"]);

        assert_eq!(
            args,
            ["burin headless", "--project", "env", "sync", "--"].map(std::ffi::OsString::from)
        );
    }
}

/// Process exit codes for `burin headless`.
///
/// `CODES` is the published contract: the generated CLI reference renders its
/// table from it, so a code cannot change here without the page changing too.
///
/// A policy stop (no progress, a spent budget, or a completion gate refusal)
/// exits `ERROR`, the same as a failure. That is deliberate: the exit code
/// answers "did the agent finish", and a stop before completion is not finished
/// even when edits landed. Nothing judges whether the goal was met: Harn's
/// `goal_outcome` stays unknown unless a run declares requirements to it, and no
/// Burin mode does. The JSON envelope's `terminal` record (`stop_owner`,
/// `stop_reason`, `work_landed`) is where a caller tells a policy stop from a
/// crash. A second non-zero code would split "not done" into cases a gate
/// cannot act on differently.
pub mod exit {
    /// Subcommand completed successfully.
    pub const OK: i32 = 0;
    /// Generic failure (an unexpected error bubbled up).
    pub const ERROR: i32 = 1;
    /// Bad usage / unknown action — the TS surface returned `2` for unparseable
    /// args and unknown subcommand actions.
    pub const USAGE: i32 = 2;
    /// Agent ran but produced no final assistant response (the TS surface's
    /// `emptyResultExitCode`).
    pub const NO_RESPONSE: i32 = 70;
    /// Cancelled via SIGINT.
    pub const SIGINT: i32 = 130;
    /// Cancelled via SIGTERM.
    pub const SIGTERM: i32 = 143;
    /// Stopped because the launching terminal or shell hung up (SIGHUP).
    pub const SIGHUP: i32 = 129;

    /// One published exit code and what it means to a caller.
    pub struct ExitCode {
        pub code: i32,
        pub meaning: &'static str,
    }

    /// Every code the binary returns, in the order the reference lists them.
    pub const CODES: &[ExitCode] = &[
        ExitCode {
            code: OK,
            meaning: "The command succeeded; for `agent`, it ended normally and its checks did not refuse the work. \
                      A run that a limit stopped also exits `0` if its checks had already passed. \
                      A run that changed no files and only reports a failing check also exits `0`. \
                      Exit `0` does not say the goal was met. \
                      The JSON `goal_outcome` stays `unknown` unless a run declares requirements, which no Burin mode does. \
                      Read `completed`, and the check results in `completion_receipt`.",
        },
        ExitCode {
            code: ERROR,
            meaning: "The command failed, or the agent stopped before completing the task. \
                      A run that changed files exits `1` while a check still fails. \
                      Read the JSON `terminal` record to tell a policy stop from a failure.",
        },
        ExitCode {
            code: USAGE,
            meaning: "The arguments were invalid; nothing ran.",
        },
        ExitCode {
            code: NO_RESPONSE,
            meaning: "The agent ran but produced no final response.",
        },
        ExitCode {
            code: SIGHUP,
            meaning: "The launching terminal hung up (`SIGHUP`).",
        },
        ExitCode {
            code: SIGINT,
            meaning: "Cancelled by the user (`SIGINT`).",
        },
        ExitCode {
            code: SIGTERM,
            meaning: "Cancelled by `SIGTERM`.",
        },
    ];

    #[cfg(test)]
    mod tests {
        use super::*;

        /// Falsifier: add a constant above without a `CODES` row, or give two
        /// rows one code, and this fails.
        #[test]
        fn every_exit_constant_is_published_once() {
            let constants = [OK, ERROR, USAGE, NO_RESPONSE, SIGINT, SIGTERM, SIGHUP];
            let published: Vec<i32> = CODES.iter().map(|row| row.code).collect();
            let mut unique = published.clone();
            unique.sort_unstable();
            unique.dedup();
            assert_eq!(unique.len(), published.len(), "a code is published twice");
            for code in constants {
                assert!(
                    published.contains(&code),
                    "exit code {code} is not in CODES"
                );
            }
            assert_eq!(
                published.len(),
                constants.len(),
                "CODES lists a code with no constant"
            );
        }
    }
}
