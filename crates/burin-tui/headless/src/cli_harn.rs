//! Clap projections of the pinned Harn parser and the shared workflow adapter.

use std::collections::HashSet;
use std::sync::LazyLock;

use clap::{
    builder::ValueParser, Arg, ArgAction, ArgMatches, Args, Command as ClapBuilder, FromArgMatches,
};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NativeCommand {
    name: String,
    aliases: Vec<String>,
    subcommand_required: bool,
    arguments: Vec<NativeArgument>,
    subcommands: Vec<NativeCommand>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NativeArgument {
    id: String,
    long: Option<String>,
    short: Option<char>,
    long_aliases: Vec<String>,
    short_aliases: Vec<char>,
    index: Option<usize>,
    required: bool,
    global: bool,
    trailing: bool,
    action: String,
    min_values: usize,
    max_values: Option<usize>,
    value_names: Vec<String>,
    possible_values: Vec<String>,
}

static NATIVE: LazyLock<std::collections::BTreeMap<String, NativeCommand>> = LazyLock::new(|| {
    #[derive(Deserialize)]
    struct Projection {
        commands: std::collections::BTreeMap<String, NativeCommand>,
    }
    serde_json::from_str::<Projection>(include_str!("../harn-arguments.generated.json"))
        .expect("generated pinned Harn argument contract")
        .commands
});

fn project(schema: &NativeCommand, mut command: ClapBuilder) -> ClapBuilder {
    command = command
        .aliases(schema.aliases.clone())
        .subcommand_required(schema.subcommand_required);
    for field in &schema.arguments {
        let action = match field.action.as_str() {
            "set" => ArgAction::Set,
            "append" => ArgAction::Append,
            "setTrue" => ArgAction::SetTrue,
            "setFalse" => ArgAction::SetFalse,
            "count" => ArgAction::Count,
            other => panic!("unsupported Harn argument action {other}"),
        };
        let mut arg = Arg::new(field.id.clone())
            .action(action)
            .required(field.required)
            .global(field.global)
            .trailing_var_arg(field.trailing)
            .num_args(field.min_values..=field.max_values.unwrap_or(usize::MAX))
            .aliases(field.long_aliases.clone())
            .short_aliases(field.short_aliases.iter().copied());
        if let Some(long) = &field.long {
            arg = arg.long(long.clone());
        }
        if let Some(short) = field.short {
            arg = arg.short(short);
        }
        if let Some(index) = field.index {
            arg = arg.index(index);
        }
        if field.max_values != Some(0) && !field.value_names.is_empty() {
            arg = arg.value_names(field.value_names.clone());
        }
        if !field.possible_values.is_empty() {
            arg = arg.value_parser(ValueParser::from(clap::builder::PossibleValuesParser::new(
                field.possible_values.clone(),
            )));
        }
        command = command.arg(arg);
    }
    for child in &schema.subcommands {
        command = command.subcommand(project(child, ClapBuilder::new(child.name.clone())));
    }
    command
}

fn native(name: &str, command: ClapBuilder) -> ClapBuilder {
    project(
        NATIVE.get(name).expect("named Harn argument owner"),
        command,
    )
}

fn persona(command: ClapBuilder) -> ClapBuilder {
    // Burin defaults to `list`; Harn requires an explicit action.
    native("persona", command).subcommand_required(false)
}

fn merge_captain(command: ClapBuilder) -> ClapBuilder {
    let mut command = native("merge-captain", command);
    for alias in burin_tui_util::harn_driver::MERGE_CAPTAIN_ALIASES {
        let child = if alias.target == "help" {
            ClapBuilder::new(alias.name).about("Show native merge-captain help")
        } else {
            command
                .find_subcommand(alias.target)
                .expect("native alias target")
                .clone()
                .name(alias.name)
        };
        command = command.subcommand(child);
    }
    command
}

fn workflow(command: ClapBuilder) -> ClapBuilder {
    command
        .subcommand_required(true)
        .subcommand(burin_tui_util::workflow_supervisor::supervisor_command())
        .subcommand(
            native("crystallize", ClapBuilder::new("crystallize")).subcommand(
                // Burin-owned activation step (`run_promote`), not a Harn
                // subcommand: without it in the parsed tree the documented
                // `workflow crystallize promote <dir>` was rejected by Clap.
                ClapBuilder::new("promote")
                    .about("Gate an accepted crystallization candidate and install it as a project tool")
                    .arg(
                        clap::Arg::new("candidate_dir")
                            .value_name("CANDIDATE_DIR")
                            .required(true),
                    )
                    .arg(
                        clap::Arg::new("run_check")
                            .long("run-check")
                            .action(clap::ArgAction::SetTrue)
                            .help("Run the tool's check in this project, which promotion requires"),
                    ),
            ),
        )
}

/// Serialize only values accepted by the owning Clap tree. Globals are emitted
/// once at their declaration; inherited Burin globals never enter native argv.
fn argv(
    command: &ClapBuilder,
    matches: &ArgMatches,
    seen: &mut HashSet<String>,
    aliases: &[burin_tui_util::harn_driver::NativeActionAlias],
) -> Vec<String> {
    let mut out = Vec::new();
    let mut positional = Vec::new();
    for arg in command.get_arguments() {
        if matches!(
            arg.get_action(),
            ArgAction::Help | ArgAction::HelpShort | ArgAction::HelpLong | ArgAction::Version
        ) {
            continue;
        }
        let id = arg.get_id().as_str();
        if seen.contains(id)
            || matches.value_source(id) != Some(clap::parser::ValueSource::CommandLine)
        {
            continue;
        }
        if arg.is_global_set() {
            seen.insert(id.to_owned());
        }
        let spelling = arg
            .get_long()
            .map(|name| format!("--{name}"))
            .or_else(|| arg.get_short().map(|name| format!("-{name}")));
        match arg.get_action() {
            ArgAction::SetTrue | ArgAction::SetFalse => {
                out.push(spelling.expect("flag spelling"));
            }
            ArgAction::Count => {
                out.extend(std::iter::repeat_n(
                    spelling.expect("count spelling"),
                    usize::from(matches.get_count(id)),
                ));
            }
            ArgAction::Set | ArgAction::Append => {
                if let Some(groups) = matches.get_raw_occurrences(id) {
                    for group in groups {
                        let mut values = group.map(|value| value.to_string_lossy().into_owned());
                        if let Some(flag) = &spelling {
                            if let Some(first) = values.next() {
                                if first.starts_with('-') || first.is_empty() {
                                    out.push(format!("{flag}={first}"));
                                } else {
                                    out.extend([flag.clone(), first]);
                                }
                            }
                            out.extend(values);
                        } else {
                            positional.extend(values);
                        }
                    }
                }
            }
            _ => {}
        }
    }
    if positional.iter().any(|value| value.starts_with('-')) {
        out.push("--".to_string());
    }
    out.extend(positional);
    if let Some((name, child_matches)) = matches.subcommand() {
        let child = command
            .find_subcommand(name)
            .expect("parsed native command");
        let alias = aliases.iter().find(|alias| alias.name == name);
        out.push(alias.map_or(name, |alias| alias.target).to_owned());
        if let Some(alias) = alias {
            for value in alias.injected {
                let explicit = child.get_arguments().any(|arg| {
                    arg.get_long()
                        .is_some_and(|long| value.strip_prefix("--") == Some(long))
                        && child_matches.value_source(arg.get_id().as_str())
                            == Some(clap::parser::ValueSource::CommandLine)
                });
                if !explicit {
                    out.push(value.to_string());
                }
            }
        }
        out.extend(argv(child, child_matches, seen, &[]));
    }
    out
}

fn parsed_argv(
    owner: fn(ClapBuilder) -> ClapBuilder,
    matches: &ArgMatches,
    default: Option<&str>,
    aliases: &[burin_tui_util::harn_driver::NativeActionAlias],
) -> Vec<String> {
    let mut command = owner(ClapBuilder::new("forwarded"));
    command.build();
    let mut result = argv(&command, matches, &mut HashSet::new(), aliases);
    if matches.subcommand().is_none() {
        if let Some(default) = default {
            result.push(default.to_owned());
        }
    }
    result
}

macro_rules! forwarded {
    ($name:ident, $owner:ident, $default:expr, $aliases:expr) => {
        #[derive(Debug)]
        pub struct $name {
            pub argv: Vec<String>,
        }

        impl Args for $name {
            fn augment_args(command: ClapBuilder) -> ClapBuilder {
                $owner(command)
            }
            fn augment_args_for_update(command: ClapBuilder) -> ClapBuilder {
                Self::augment_args(command)
            }
        }
        impl FromArgMatches for $name {
            fn from_arg_matches(matches: &ArgMatches) -> Result<Self, clap::Error> {
                Ok(Self {
                    argv: parsed_argv($owner, matches, $default, $aliases),
                })
            }
            fn update_from_arg_matches(&mut self, matches: &ArgMatches) -> Result<(), clap::Error> {
                *self = Self::from_arg_matches(matches)?;
                Ok(())
            }
        }
    };
}

forwarded!(AgentsArgs, persona, Some("list"), &[]);
forwarded!(PersonaArgs, persona, Some("list"), &[]);
forwarded!(
    MergeCaptainArgs,
    merge_captain,
    None,
    burin_tui_util::harn_driver::MERGE_CAPTAIN_ALIASES
);

forwarded!(WorkflowArgs, workflow, None, &[]);

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Command as ParsedCommand};
    use clap::{error::ErrorKind, FromArgMatches, Parser};

    #[test]
    fn native_and_workflow_flags_are_checked_before_dispatch() {
        let invocations: &[&[&str]] = &[
            &["persona", "list", "--not-a-real-flag"],
            &["agents", "inspect", "fixture", "--not-a-real-flag"],
            &["merge-captain", "run", "--not-a-real-flag"],
            &["workflow", "supervisor", "list", "--not-a-real-flag"],
            &["workflow", "crystallize", "--not-a-real-flag"],
        ];
        for words in invocations {
            let error =
                Cli::try_parse_from(std::iter::once("burin headless").chain(words.iter().copied()))
                    .expect_err("the native handler must not receive an undeclared flag");
            assert_eq!(
                error.kind(),
                ErrorKind::UnknownArgument,
                "{words:?}: {error}"
            );
        }
    }

    #[test]
    fn nested_native_projection_preserves_values_and_separates_global_owners() {
        let parsed = Cli::try_parse_from([
            "burin headless",
            "--project",
            "/tmp/workspace",
            "persona",
            "inspect",
            "fixture",
            "--manifest",
            "personas.json",
            "--json",
        ])
        .expect("typed nested command");
        assert_eq!(parsed.project.as_deref(), Some("/tmp/workspace"));
        let ParsedCommand::Persona(args) = parsed.command else {
            panic!("persona command");
        };
        assert_eq!(
            args.argv,
            [
                "--manifest",
                "personas.json",
                "inspect",
                "--json",
                "fixture"
            ]
        );
        let parsed = Cli::try_parse_from(["burin headless", "agents"]).expect("default list");
        let ParsedCommand::Agents(args) = parsed.command else {
            panic!("agents command");
        };
        assert_eq!(args.argv, ["list"]);
    }

    #[test]
    fn typed_workflow_keeps_the_burin_supervisor_and_native_crystallize_contracts() {
        let parsed = Cli::try_parse_from([
            "burin headless",
            "workflow",
            "supervisor",
            "drain-dlq",
            "--force",
        ])
        .expect("Burin supervisor contract");
        let ParsedCommand::Workflow(args) = parsed.command else {
            panic!("workflow command");
        };
        assert_eq!(args.argv, ["supervisor", "drain-dlq", "--force"]);
        assert!(
            Cli::try_parse_from(["burin headless", "workflow", "supervisor", "replay"]).is_err()
        );
        assert!(Cli::try_parse_from([
            "burin headless",
            "workflow",
            "crystallize",
            "--from",
            "trace.jsonl",
            "--out",
            "mined.harn"
        ])
        .is_ok());
        let parsed = Cli::try_parse_from([
            "burin headless",
            "workflow",
            "crystallize",
            "promote",
            ".harn/crystallization/candidate",
        ])
        .expect("Burin promote contract");
        let ParsedCommand::Workflow(args) = parsed.command else {
            panic!("workflow command");
        };
        assert_eq!(
            args.argv,
            ["crystallize", "promote", ".harn/crystallization/candidate"]
        );
    }

    #[test]
    fn internal_nested_help_remains_a_refusal() {
        for words in [
            vec!["merge-captain", "--help"],
            vec!["merge-captain", "run", "--help"],
        ] {
            let error = Cli::command_with_visibility(|_| false)
                .try_get_matches_from(std::iter::once("burin headless").chain(words))
                .expect_err("internal help must stay disabled");
            assert_ne!(error.kind(), ErrorKind::DisplayHelp);
            assert_ne!(
                error.kind(),
                ErrorKind::DisplayHelpOnMissingArgumentOrSubcommand
            );
        }
    }

    #[test]
    fn forwarded_values_round_trip_without_becoming_options() {
        for (input, expected) in [
            (
                vec!["compile-prompt", "--prompt=--literal"],
                vec!["compile-prompt", "--prompt=--literal"],
            ),
            (
                vec!["inspect", "--", "--literal"],
                vec!["inspect", "--", "--literal"],
            ),
            (
                vec!["inspect", "--json", "--", "--literal"],
                vec!["inspect", "--json", "--", "--literal"],
            ),
        ] {
            let parsed =
                Cli::try_parse_from(["burin headless", "persona"].into_iter().chain(input))
                    .expect("valid native values");
            let ParsedCommand::Persona(args) = parsed.command else {
                panic!("persona command");
            };
            assert_eq!(args.argv, expected);
            let native = burin_tui_util::harn_driver::persona_native_args(&args.argv);
            assert!(Cli::try_parse_from(
                std::iter::once("burin headless".to_owned()).chain(native)
            )
            .is_ok());
        }
    }

    #[test]
    fn native_globals_and_aliases_round_trip_through_the_existing_driver() {
        for (alias, target) in [("sweep", "run"), ("status", "help"), ("plan", "help")] {
            let matches = Cli::command_with_visibility(|_| true)
                .try_get_matches_from([
                    "burin headless",
                    "merge-captain",
                    alias,
                    "--spend-policy",
                    "Fixture.toml",
                ])
                .expect("typed alias and native global with internal help hidden");
            let parsed = Cli::from_arg_matches(&matches).expect("actual visibility projection");
            let ParsedCommand::MergeCaptain(args) = parsed.command else {
                panic!("merge-captain command");
            };
            let native = burin_tui_util::harn_driver::merge_captain_native_args(&args.argv);
            assert_eq!(
                native[..4],
                ["merge-captain", "--spend-policy", "Fixture.toml", target]
            );
            assert_eq!(
                native.iter().any(|value| value == "--once"),
                alias == "sweep"
            );
            if alias == "sweep" {
                assert!(Cli::try_parse_from(
                    std::iter::once("burin headless".to_owned()).chain(native)
                )
                .is_ok());
            }
        }
        let parsed = Cli::try_parse_from(["burin headless", "merge-captain", "sweep", "--once"])
            .expect("explicit alias flag");
        let ParsedCommand::MergeCaptain(args) = parsed.command else {
            panic!("merge-captain command");
        };
        assert_eq!(args.argv, ["run", "--once"]);
        let parsed = Cli::try_parse_from([
            "burin headless",
            "agents",
            "--manifest=--CaseSensitive",
            "list",
        ])
        .expect("native option value");
        let ParsedCommand::Agents(args) = parsed.command else {
            panic!("agents command");
        };
        assert_eq!(
            burin_tui_util::harn_driver::agents_native_args(&args.argv),
            ["persona", "--manifest=--CaseSensitive", "list"]
        );
    }
}
