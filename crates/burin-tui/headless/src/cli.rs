//! The clap (derive) command tree for the Rust headless surface (#1379).
//!
//! Covers the dispatchable subcommands from the TS surface plus Rust-native
//! follow-ons such as `import-pack`. The flag surface mirrors the TS
//! per-subcommand arg parsing closely enough to be a drop-in CLI; the
//! big-subsystem delegators keep a permissive trailing-args bucket since their
//! flags are forwarded to harn verbatim in the TS surface.

use burin_feature_flags::{FeatureFlags, LaunchSurface};
use clap::{Args, CommandFactory, Parser, Subcommand, ValueEnum};

pub use crate::cli_agent::AgentArgs;
use crate::cli_checkpoints::CheckpointArgs;
use crate::cli_forwarded::{
    AttachArgs, ChannelsArgs, GuiArgs, ImportArgs, KeysArgs, LearnArgs, LibrarianArgs, MemoryArgs,
    PermissionsArgs, RepoHudArgs, ServeArgs, SubagentsArgs,
};
use crate::cli_harn::{AgentsArgs, MergeCaptainArgs, PersonaArgs, WorkflowArgs};
use crate::surface_disposition::unserved_long_about;

/// Explicit model reasoning effort requested by a headless run.
#[derive(Clone, Copy, Debug, Eq, PartialEq, ValueEnum)]
pub enum ReasoningEffort {
    None,
    Low,
    Medium,
    High,
    Xhigh,
    Max,
}

impl ReasoningEffort {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
            Self::Xhigh => "xhigh",
            Self::Max => "max",
        }
    }
}

/// Burin headless CLI — non-interactive subcommands, JSON in / JSON out.
#[derive(Debug, Parser)]
#[command(
    name = "burin headless",
    bin_name = "burin headless",
    about = "Burin headless subcommands (non-interactive, JSON in / JSON out).",
    disable_help_subcommand = true,
    // `help` and `version` are real subcommands here (the TS surface treats
    // them as dispatchable), so suppress clap's auto -h/-V to avoid a clash.
    disable_version_flag = true
)]
pub struct Cli {
    /// Project root (defaults to CWD). Mirrors the TS `--project/-p` global.
    #[arg(long, short = 'p', global = true)]
    pub project: Option<String>,

    /// Emit compact single-line JSON instead of pretty-printed JSON.
    #[arg(long, global = true)]
    pub print_json: bool,

    // Global rather than agent-only (bc#7536) because it selects which policy
    // document every permission-evaluating surface reads. When `agent` owned
    // it, `permissions explain` and `permissions list` could only ever answer
    // for an unacknowledged workspace, so a probe run beside a trusted agent
    // reported a refusal the agent never met. Kept out of the rendered help,
    // which repeats a global on every subcommand page.
    /// Acknowledge that this non-interactive invocation may execute workspace
    /// code and configuration. Default-off; no trust-ledger decision persists.
    #[arg(long, global = true)]
    pub trust_workspace: bool,

    // Global for the same reason as `--trust-workspace`: it changes the policy
    // document every permission-evaluating surface reads, so `permissions
    // explain` must be able to answer under it.
    /// Read the workspace as data only, for a checkout you do not own. Refuses
    /// command, network, desktop-control and edit tools by policy, and loads no
    /// configuration from the workspace: no MCP servers, skills, permission
    /// policy, provider catalog or endpoints, `.env`, or `harn` binary.
    #[arg(long, global = true, conflicts_with = "trust_workspace")]
    pub workspace_as_data: bool,

    /// Load no configuration from the workspace, while a trusted run may still
    /// execute its commands: no MCP servers, skills, permission policy,
    /// provider catalog or endpoints, `.env`, or `harn` binary come from it.
    /// For a checkout you run but do not let steer this process, such as a
    /// pull request reviewed while a model key is in the environment.
    #[arg(long, global = true, conflicts_with = "workspace_as_data")]
    pub ignore_workspace_config: bool,

    #[command(subcommand)]
    pub command: Command,
}

impl Cli {
    pub fn launch_command() -> clap::Command {
        let flags = FeatureFlags::new();
        Self::command_with_visibility(|surface| flags.is_surface_visible(surface))
    }

    /// Public reference output is the release projection, independent of local dogfood flags.
    pub fn release_command() -> clap::Command {
        Self::command_with_visibility(|_| false)
    }

    pub fn command_with_visibility(visible: impl Fn(LaunchSurface) -> bool) -> clap::Command {
        let help = burin_tui_util::local_agent_attach::attach_help_text("");
        let mut command = Self::command()
            .mut_subcommand("attach", |attach| attach.long_about(help.trim().to_owned()));
        let actions = session_actions_with_visibility(&visible).join(", ");
        command = command.mut_subcommand("sessions", |sub| {
            sub.mut_arg("action", |arg| {
                arg.index(1)
                    .help(format!("Action: {actions}. Defaults to list."))
            })
            .mut_arg("target", |arg| arg.index(2))
            .mut_arg("rest", |arg| arg.index(3))
        });
        let names: Vec<_> = command
            .get_subcommands()
            .map(|sub| sub.get_name().to_owned())
            .collect();
        for name in names {
            if let Some(surface) = LaunchSurface::owning_headless_command(&name) {
                command = command.mut_subcommand(&name, |sub| {
                    let hidden = surface.internal_only() || !visible(surface);
                    if hidden && surface.internal_only() {
                        hide_internal_help(sub.hide(true))
                    } else {
                        sub.hide(hidden).disable_help_flag(hidden)
                    }
                });
            }
        }
        command
    }

    pub fn public_command_visible(name: &str) -> bool {
        LaunchSurface::owning_headless_command(name).is_none_or(|surface| {
            !surface.internal_only() && FeatureFlags::new().is_surface_visible(surface)
        })
    }
}

fn hide_internal_help(command: clap::Command) -> clap::Command {
    let children: Vec<_> = command
        .get_subcommands()
        .map(|child| child.get_name().to_owned())
        .collect();
    let mut command = command
        .disable_help_flag(true)
        .disable_help_subcommand(true);
    for child in children {
        command = command.mut_subcommand(child, hide_internal_help);
    }
    command
}

#[cfg(test)]
#[path = "cli_launch_parser_tests.rs"]
mod launch_parser_tests;

pub fn session_actions_with_visibility(
    visible: impl Fn(LaunchSurface) -> bool,
) -> Vec<&'static str> {
    [
        "list",
        "inspect",
        "export",
        "import",
        "validate",
        "report",
        "review",
        "redaction-preview",
        "retention",
        "sweep",
        "clear",
    ]
    .into_iter()
    .filter(|name| {
        LaunchSurface::owning_headless_command(name)
            .is_none_or(|surface| !surface.internal_only() && visible(surface))
    })
    .collect()
}

/// All headless subcommands. Ordering follows the TS registry, with
/// Rust-native additions inserted near related import/package flows.
#[derive(Debug, Subcommand)]
pub enum Command {
    /// Print usage + the subcommand inventory.
    Help,
    /// Print the CLI name + version.
    #[command(short_flag = 'V', long_flag = "version")]
    Version,
    /// Resolve a model selector through the product's provider catalog and
    /// print the route it will actually use. The eval driver calls this so a
    /// selector is validated by the same resolver the run will use, instead of
    /// by a second implementation that can disagree with it.
    ResolveModel(ResolveModelArgs),
    /// Echo a task / stdin input stream back as JSON.
    Echo(EchoArgs),
    /// Run one agent task (drives the in-process harn engine).
    Agent(Box<AgentArgs>),
    /// Create, inspect, and safely restore Git checkpoints.
    Checkpoint(CheckpointArgs),
    /// Inspect a Harn Agents API server, or submit a task to it.
    Attach(AttachArgs),
    /// Run and inspect agent jobs.
    #[command(
        long_about = "Forwards the action verb and every remaining argument to `harn persona`, appending \
         `--json`. Defaults to `list` when no verb is given. The accepted verbs and flags are \
         Harn's, not Burin's, so consult `harn persona --help` for the authoritative surface. \
         Mutating verbs mutate Harn persona state."
    )]
    Agents(AgentsArgs),
    /// Audit and revoke remembered approval rules.
    #[command(
        long_about = "Actions: `list` (default, alias `ls`) and `revoke <rule-id>` (aliases `remove`, `rm`). \
         No flags. `list` reads the user and workspace permission-policy documents and prints \
         where each remembered rule is stored. `revoke` deletes one rule by id so that tool call \
         prompts again."
    )]
    Approvals(ApprovalsArgs),
    /// Run provider credential health checks.
    #[command(
        long_about = "No actions and no flags: output is always JSON. Reports which provider API keys are \
         present and whether each came from the environment or the project `.env`. This is a \
         presence check only — it never calls a provider, so a key that is present but invalid \
         still reports as configured."
    )]
    Check,
    /// List the command inventory.
    #[command(
        long_about = "No actions and no flags; unexpected arguments are refused. Prints the same subcommand inventory \
         as `burin headless help`, from the one table that also backs this CLI's dispatch."
    )]
    Commands,
    /// Inspect channel emits, matches, batches.
    #[command(
        long_about = "Actions: `list` (default, alias `ls`), `inspect <event-id|channel>` (alias `show`, \
         prefix match allowed), and `emit <name> --payload <json>`. Flags: `--json`, `--session \
         <id>`, `--limit <n>` (default 20, clamped 1-200), `--payload <json>`. `list` and \
         `inspect` read the session store; `emit` writes a new channel event into it."
    )]
    Channels(ChannelsArgs),
    /// Show repo context readiness and provenance.
    #[command(
        long_about = "No actions. Only the output-format flags are read (`--json`, `--jsonl`, `--output \
         json|jsonl`); every other flag is ignored. Reports whether the repository context and \
         indexing service is ready for this project, and why it is degraded when it is not. \
         Read-only."
    )]
    Context(OutputArgs),
    /// Diagnose local runtime configuration.
    #[command(
        long_about = "No actions and no flags: output is always JSON. Reports which provider credentials are \
         configured and from where, and which MCP config files exist with how many servers each \
         declares. Credential values are reduced to booleans and never printed. Read-only, no \
         network."
    )]
    Diagnose,
    /// Scan or inspect the repo environment profile.
    Env(EnvArgs),
    /// Run eval fixtures.
    #[command(long_about = unserved_long_about("eval"))]
    Eval(EvalArgs),
    /// Emit a GUI handoff link for the current project/session context.
    #[command(
        long_about = "Optional leading `open` verb. Flags: `--file`/`-f <path>` (or the first positional), \
         `--line`/`-l <n>`, `--column`/`--col`/`-c <n>`, the four `--selection-*` values (all \
         required together), `--session <id>`, `--summary <text>`. Prints a `burin://` deep link \
         that opens this project, optionally at a file and selection, in the macOS app. Writes \
         nothing."
    )]
    Gui(GuiArgs),
    /// Manage provider credentials.
    #[command(
        long_about = "Actions: `list` (default, alias `status`), `get <provider>`, `set <provider> --from-env \
         <ENV_VAR>` (alias `add`), `delete <provider>` (aliases `clear`, `remove`). Flags: \
         `--json`, `--jsonl`, `--output <text|json|jsonl>`. New values are taken only from a \
         named environment variable, so no secret enters argv; `--from-env` is accepted only in \
         exactly that four-token form. `set` and `delete` write the credential store (macOS \
         Keychain by default). Note that `get` prints the stored secret."
    )]
    Keys(KeysArgs),
    /// Import compatible agent config / skills from another tool.
    #[command(
        long_about = "Takes the source tool as the first positional. This surface does not currently perform \
         an import: it renders an import report that the headless caller never populates, so the \
         result is empty. `--dry-run` appears in the pipeline's usage text but is read by \
         nothing."
    )]
    Import(ImportArgs),
    /// Import and run a trusted local .harnpack bundle.
    #[command(name = "import-pack")]
    #[command(
        long_about = "Positional: the `.harnpack` bundle path (local only; URLs are refused). Flags: \
         `--allow-unsigned`, `--remember-unsigned` (mutually exclusive), `--trigger-id <id>`, \
         `--event-id <id>`. Validates, trusts, and then actually runs the bundle's workflow, so \
         its network and tool effects are the pack's. Writes a receipt under `.burin/receipts/`; \
         `--remember-unsigned` also records trust in `~/.burin/harnpack-trust.json`. Unsigned \
         packs are refused without one of the two trust flags."
    )]
    ImportPack(ImportPackArgs),
    /// Manage learned skill proposals.
    #[command(
        long_about = "Actions: `status` (default), `list` (alias `ls`), `curate` (alias `crystallize`), \
         `accept <id>`, `reject <id>`, `on` (alias `enable`), `off` (alias `disable`). No flags \
         beyond output format. Reviews the skills Burin proposed from your own sessions. `accept` \
         writes a skill into `.claude/skills/`; `curate` calls a model and can spend provider \
         credit; `on`/`off`/`reject` mutate durable learning state."
    )]
    Learn(LearnArgs),
    /// See and change what Burin learned about this project.
    #[command(
        long_about = "Actions: `list` (default, alias `ls`, flags `--scope project|user`, `--status \
         accepted|pending|rejected`), `add [--scope project|user] [--pin] <text>`, `forget <id>`, \
         `accept <id>`, `reject <id>`. Ids accept a unique prefix. The store is Harn's session \
         store under the project's `.harn/` (user scope: `~/.burin/agent-context`). `add`, \
         `forget`, `accept`, and `reject` mutate it; a forgotten rule is not re-learned."
    )]
    Memory(MemoryArgs),
    /// Manage prompt-librarian candidates.
    #[command(
        long_about = "Actions: `stats` (default), `refresh`, `list`, `accept <id>`, `reject <id>`, `opt-out \
         <id>`, `opt-in <id>`, `export`, `wipe`. No flags beyond output format. Manages the \
         reusable prompt fragments harvested from your transcripts. The store is Harn's session \
         store, not a project file. `accept`, `reject`, `opt-in`, `opt-out`, and `wipe` mutate \
         it."
    )]
    Librarian(LibrarianArgs),
    /// Run merge-captain supervision.
    #[command(
        long_about = "`sweep` runs one pass (`harn merge-captain run --once`). `status` and `plan` are retired \
         aliases that now print help. Any other verb, and every flag, is forwarded unchanged to \
         `harn merge-captain`, whose sub-commands are `run`, `ladder`, `iterate`, `audit`, and \
         `mock`. Writes a receipt, by default under `.harn-runs/merge-captain/`."
    )]
    MergeCaptain(MergeCaptainArgs),
    /// Read / write / enumerate path-scoped metadata.
    PathMetadata(PathMetadataArgs),
    /// View, explain, and edit Harn permission policy rules.
    #[command(
        long_about = "Actions: `list` (default), `add <allow|ask|deny>`, `remove <rule-id>` (alias `rm`), \
         `explain`, `validate`, `trust`, `import-opencode`, `add-read-root`, `remove-read-root`. Flags, accepted as `--flag value` or \
         `--flag=value`: `--layer <user|workspace>`, `--approval-mode <mode>`, and for `add` at \
         least one matcher from `--tool`, `--tool-kind`, `--side-effect`, `--path`, `--command`, \
         `--url`, `--domain`, `--mcp-server`, `--mcp-tool`, `--env-mode`, plus `--id` and \
         `--reason`; `explain` also takes `--tool`, `--path`, `--command`, `--url`; `trust` takes \
         `--show`, `--revoke`, or `--forget`; `import-opencode` takes `--dry-run` and `--path \
         <file>`. `add-read-root <dir>` lets the agent read one directory outside the workspace \
         and never write it, in every workspace; `remove-read-root <dir>` withdraws it. `list`, \
         `explain`, and `validate` read only. The rest write the permission \
         policy or the workspace-trust ledger and record a mutation receipt."
    )]
    Permissions(PermissionsArgs),
    /// Run persona supervision.
    #[command(
        long_about = "Forwards to `harn persona`, appending `--json`, and defaults a bare invocation to \
         `list`. Because `--json` is appended, verbs that do not accept it will fail; pass the \
         verb's own flags explicitly. The verb set is Harn's — see `harn persona --help`. \
         Read-only for `list` and `inspect`; `activate`, `pause`, `resume`, `disable`, `tick`, \
         and `trigger` write durable persona state."
    )]
    Persona(PersonaArgs),
    /// Run local preflight checks.
    Preflight(PreflightArgs),
    /// Review an editable markdown plan with the cross-family reviewer.
    PlanReview(PlanReviewArgs),
    /// Monitor pull request health.
    #[command(
        long_about = "Positionals name the pull request, as `owner/repo 123`, `owner/repo#123`, `#123`, or a \
         full GitHub URL. It accepts no flags — every `-`-prefixed token is discarded before \
         parsing. Reads the PR through the `gh` CLI, so `gh` must be installed and authenticated. \
         On a failing check or a merge conflict it creates a worktree and runs the bundle's \
         setup, verification, and repair commands, leaving a trail under \
         `.burin/workflows/pr-monitor/`."
    )]
    PrMonitor(PrMonitorArgs),
    /// Render a PR/issue triage feed report.
    Triage(TriageArgs),
    /// Preview Project HUD context lines and fact diagnostics.
    #[command(
        long_about = "Positionals are directories, defaulting to `.`. Note that a bare directory is consumed \
         as the action verb, so use `repo-hud preview <dir>` to scope it. Flags: `--level \
         <off|deterministic|stored_facts|path_scoped>`, `--entry-limit <n>` (default 8), \
         `--line-budget <n>` (default 220). Shows exactly the Project HUD block that would be \
         injected into the model's context, its token cost, and how fresh each fact is. \
         Read-only."
    )]
    RepoHud(RepoHudArgs),
    /// Run REPL-compatible commands.
    #[command(
        long_about = "Starts Harn's interactive REPL and forwards every argument to `harn repl`, which itself \
         takes none. It blocks on stdin, so it is not usable as a non-interactive JSON-out \
         command despite living on this surface."
    )]
    Repl,
    /// Run commands inside the agent's sandbox and report what they can reach.
    #[command(
        long_about = "Action: `probe`. Runs each check under the same confinement an agent run in \
         this project gets, and reports whether its command ran and whether its paths could be \
         read, plus the `HOME`, `PYTHONUSERBASE`, and `XDG_CACHE_HOME` a confined child holds. \
         One check comes from the command after `--` and any `--path <p>` flags; several come \
         from `--input <file|->`, a JSON object `{\"checks\": [{\"id\", \"argv\", \"paths\", \
         \"env\", \"timeout_ms\"}]}`, where `env` is laid over the command's environment. \
         A relative path is resolved against the project root, where the command runs, and \
         reported absolute. `--sandbox-profile <name>` probes another profile. Prints \
         `burin.sandbox_probe.v1` JSON on stdout and one plain line per finding on stderr, \
         including the `permissions add-read-root` command for a directory the agent cannot \
         read. When this machine cannot install the sandbox, every answer is `unmeasured`. \
         Its own output goes to a temporary directory inside the project, which it removes. \
         Like any agent command, a confined child may leave Harn's toolchain cache \
         (`.harn-toolchain-cache/`, `.harn-tmp/`) in the project."
    )]
    Sandbox(SandboxArgs),
    /// Scan the project workspace (drives the in-process harn engine).
    #[command(
        long_about = "No actions and no flags: unexpected arguments are refused. Runs \
         one live agent turn with a fixed task, the catalog default model, and approvals set to \
         auto, then writes the transcript and run record under `.harn/`. This costs a model call."
    )]
    Scan,
    /// Start the local Harn Agents API server for attachable clients.
    #[command(
        long_about = "Flags: `--bind <addr>` (default `127.0.0.1:8787`, or `127.0.0.1:8789` for ACP \
         WebSocket), `--api-key <key>` (or `HARN_SERVE_API_KEY`), `--public-url <url>`, \
         `--pipeline <file.harn>` (default `mode/auto.harn`), `--transport \
         <agents-api|acp-websocket>`, `--session-environment <inherited|isolated>` (ACP \
         WebSocket; the environment for clients that choose none, default `inherited`), \
         `--json`, `--dry-run`, `--no-auth`, `--no-web`. A \
         non-loopback `--bind` requires a key and refuses `--no-auth`. Opens a network listener \
         and writes `.burin/local-agent-server.json` (mode 0600) so `burin headless attach` can \
         find it, removing that file on exit. `--dry-run` writes nothing."
    )]
    Serve(ServeArgs),
    /// Start, stop, steer, resume, or inspect one served ACP session.
    Session(SessionArgs),
    /// List, inspect, report on, and exchange saved sessions.
    Sessions(SessionsArgs),
    /// Record the repository's checks and conventions for every agent session.
    #[command(
        long_about = "Records the repository's declared checks (Makefile and justfile targets, \
         package scripts, CI steps) and convention files in `.burin/environment-profile.json`, \
         which every agent session's first turn reads. `--scan-only` performs the same scan."
    )]
    Setup(SetupArgs),
    /// Inspect local project status.
    #[command(
        long_about = "No actions, and only the output-format flags are read. Reports whether this project's \
         workspace service is running: PID, uptime, LSP languages, socket path, and intake \
         readiness, plus what to run when it is not. Read-only."
    )]
    Status(OutputArgs),
    /// Manage subagents under the current session.
    #[command(
        long_about = "Actions: `list` (default), `pause <handle>`, `resume <handle>`, `cancel <handle>`, `stop \
         <handle>` (alias `graceful-stop`), `inspect <handle>`. Flags: `list` takes `--status \
         <all|running|suspended>` (default `running`) and `--session <id>`; `pause` and `cancel` \
         take `--reason <text>`; `resume` takes `--input <text>` and `--no-continue-transcript`; \
         `stop` takes `--reason <text>` and `--hard`. `list` and `inspect` read; the rest mutate \
         the live worker registry of the Harn process they run in."
    )]
    Subagents(SubagentsArgs),
    /// Remove generated local project state.
    #[command(long_about = unserved_long_about("teardown"))]
    Teardown(UnservedArgs),
    /// Inspect Harn workflows or crystallize project traces.
    #[command(
        long_about = "Two families, and one of them is required. `workflow supervisor <list|status \
         <id>|drain-dlq|replay <id>|catchup>` inspects and repairs this project's Harn workflow \
         orchestrator; it takes `--force` on `drain-dlq` (which refuses to act without it), and \
         `--apply` on `catchup`. `workflow \
         crystallize promote <candidate-dir>` installs a mined trace into `.burin/capabilities/` \
         and `.burin/skills/` after gating on a strict check and the test suite; any other \
         crystallize argument is forwarded to `harn crystallize`. Requires `harn.toml` at the \
         project root."
    )]
    Workflow(WorkflowArgs),
}

/// `echo` — optional `--task`/positional message + `--stdin` to slurp lines.
#[derive(Debug, Args)]
pub struct EchoArgs {
    /// The task / message to echo. May also be given positionally.
    #[arg(long)]
    pub task: Option<String>,
    /// Read newline-delimited JSON envelopes from stdin and include them.
    #[arg(long)]
    pub stdin: bool,
    /// Positional message words (joined with spaces when `--task` is absent).
    #[arg(trailing_var_arg = true)]
    pub message: Vec<String>,
}

/// `env` — `scan` (default), `profile`, `commands`, `lifecycle`, or `sync`, with everything else forwarded.
#[derive(Debug, Args)]
pub struct EnvArgs {
    /// Action: `scan` (default), `profile`, `commands`, `lifecycle`, or `sync`.
    #[arg(default_value = "scan", allow_hyphen_values = true)]
    pub action: String,
    /// Trailing args forwarded to the env pipeline or native env action.
    #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
    pub rest: Vec<String>,
}

/// `preflight` — `--model` + `--timeout` shape the pipeline input.
#[derive(Debug, Args)]
pub struct ResolveModelArgs {
    /// The selector to resolve. Omitted resolves what a run with no `--model`
    /// would use: the saved model choice when one is set, else the catalog
    /// default.
    #[arg(long)]
    pub model: Option<String>,
    /// Also require that the resolved provider has a usable credential.
    #[arg(long)]
    pub require_credential: bool,
}

#[derive(Debug, Args)]
pub struct PreflightArgs {
    /// Model to preflight against.
    #[arg(long)]
    pub model: Option<String>,
    /// Timeout in seconds.
    #[arg(long)]
    pub timeout: Option<u64>,
    /// The command that decides whether the run this preflights is green.
    /// Same contract (and same pipeline-input key) as `agent --verify-command`;
    /// supersedes `BURIN_VERIFY_COMMAND`.
    #[arg(long)]
    pub verify_command: Option<String>,
    /// Whether this run must produce an executable, which decides whether the
    /// build preflight probes the linker before the run starts. Declared here
    /// when the task knows; otherwise it is derived from `--verify-command`'s
    /// shape, and the derivation is recorded as such in the preflight receipt.
    #[arg(long)]
    pub needs_link: Option<bool>,
    /// Positional task words.
    #[arg(trailing_var_arg = true)]
    pub rest: Vec<String>,
}

/// `plan-review` — review markdown from `--file` or stdin.
#[derive(Debug, Args)]
pub struct PlanReviewArgs {
    /// Plan title used in the reviewer prompt.
    #[arg(long)]
    pub title: Option<String>,
    /// Markdown file to review. When omitted, stdin is read.
    #[arg(long)]
    pub file: Option<String>,
    /// Author model id / alias.
    #[arg(long, short = 'm')]
    pub model: Option<String>,
    /// Explicit reviewer model override.
    #[arg(long)]
    pub reviewer_model: Option<String>,
    /// Provider for the explicit reviewer override.
    #[arg(long)]
    pub reviewer_provider: Option<String>,
}

/// `triage` — render a Start My Day / PR issue triage feed.
#[derive(Debug, Args)]
pub struct TriageArgs {
    /// Action: `report` (default).
    #[arg(default_value = "report")]
    pub action: String,
    /// JSON feed file from `std/triage`.
    #[arg(long)]
    pub feed: Option<String>,
    /// Positional / future args.
    #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
    pub rest: Vec<String>,
}

/// `path-metadata` — get | set | entries with namespace/data/kind opts.
#[derive(Debug, Args)]
pub struct PathMetadataArgs {
    /// Action: `get` | `set` | `entries`.
    #[arg(default_value = "entries")]
    pub action: String,
    /// The target path (required for get/set).
    pub path: Option<String>,
    /// Namespace slug, e.g. `burin:enrichment`.
    #[arg(long)]
    pub namespace: Option<String>,
    /// JSON-encoded object payload (for `set`).
    #[arg(long)]
    pub data: Option<String>,
    /// Resolution kind, e.g. `dir` for hierarchical directory scope.
    #[arg(long)]
    pub kind: Option<String>,
}

/// `sandbox` — questions answered inside the agent's own confinement.
#[derive(Debug, Args)]
pub struct SandboxArgs {
    #[command(subcommand)]
    pub action: SandboxAction,
}

#[derive(Debug, Subcommand)]
pub enum SandboxAction {
    /// Run commands and read paths inside the agent's sandbox.
    Probe(SandboxProbeArgs),
    /// Approve the exact bytes of this workspace's `.burin/sandbox.json`, so
    /// agent runs get the grants it declares. Recorded as a sha256 in your own
    /// sandbox policy; an edited file grants nothing until approved again.
    ApproveProject,
    /// Withdraw an approval: this workspace's current file, or the named sha256.
    RevokeProject(SandboxRevokeProjectArgs),
}

#[derive(Debug, Args)]
pub struct SandboxRevokeProjectArgs {
    /// The approved sha256 to withdraw; defaults to the workspace's current file.
    pub sha256: Option<String>,
}

#[derive(Debug, Args)]
pub struct SandboxProbeArgs {
    /// Mode whose command permissions to check.
    #[arg(long, default_value = "")]
    pub mode: String,
    /// Check access to the project's Python environment without running it.
    #[arg(long, conflicts_with_all = ["input", "paths", "command"])]
    pub python_environment: bool,
    /// Sandbox profile to probe; defaults to the one an agent run would use.
    #[arg(long)]
    pub sandbox_profile: Option<String>,
    /// Read the checks as JSON from this file, or `-` for stdin.
    #[arg(long, conflicts_with_all = ["paths", "command"])]
    pub input: Option<String>,
    /// A path to test for readability. Repeatable.
    #[arg(long = "path")]
    pub paths: Vec<String>,
    /// The command to run inside the sandbox, after `--`.
    #[arg(last = true)]
    pub command: Vec<String>,
}

/// `session` — typed remote lifecycle controls for one served ACP session.
#[derive(Debug, Args)]
pub struct SessionArgs {
    #[command(subcommand)]
    pub action: SessionAction,
}

#[derive(Debug, Subcommand)]
pub enum SessionAction {
    /// Create a session and start its first prompt turn.
    Start(SessionStartArgs),
    /// Cancel the active turn at its next safe boundary.
    Stop(SessionTargetArgs),
    /// Redirect the active turn before its next model call. Answers once Harn
    /// inserted the message; on an idle session the steer opens a turn.
    Steer(SessionSteerArgs),
    /// Restore a session from its latest durable checkpoint.
    Resume(SessionTargetArgs),
    /// Read the served session's current lifecycle state.
    Status(SessionTargetArgs),
}

#[derive(Debug, Args)]
#[group(skip)]
#[command(group = clap::ArgGroup::new("endpoint").required(true).multiple(false).args(["acp_url", "control_socket"]))]
pub struct RemoteSessionEndpointArgs {
    /// Served ACP WebSocket endpoint, e.g. `ws://127.0.0.1:8789/acp`.
    #[arg(long, value_name = "URL")]
    pub acp_url: Option<String>,
    /// Control socket of a live `burin headless agent --control-socket PATH`
    /// run. Serves `status`, `stop`, and `steer` only: a one-shot run cannot
    /// start or reload itself, so those two verbs need a served endpoint.
    #[arg(long, value_name = "PATH")]
    pub control_socket: Option<String>,
    /// Bearer token for an authenticated served endpoint.
    #[arg(long, value_name = "KEY")]
    pub api_key: Option<String>,
    /// Per-round-trip deadline in milliseconds.
    #[arg(
        long,
        value_name = "MS",
        default_value_t = 30_000,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub timeout_ms: u64,
}

#[derive(Debug, Args)]
pub struct SessionTargetArgs {
    /// Canonical id of the served session. Over `--control-socket`, `-` means
    /// "the one session this socket serves".
    pub session_id: String,
    #[command(flatten)]
    pub endpoint: RemoteSessionEndpointArgs,
}

#[derive(Debug, Args)]
pub struct SessionSteerArgs {
    /// Canonical id of the running session. Over `--control-socket`, `-` means
    /// "the one session this socket serves".
    pub session_id: String,
    /// Instruction to splice into the transcript at the next steer checkpoint.
    #[arg(long, value_name = "TEXT")]
    pub text: String,
    /// Replace the current task with this objective. Omit to add an instruction.
    #[arg(long, value_name = "TEXT")]
    pub goal: Option<String>,
    #[command(flatten)]
    pub endpoint: RemoteSessionEndpointArgs,
}

#[derive(Debug, Args)]
pub struct SessionStartArgs {
    /// First task sent after `session/new`.
    #[arg(long, value_name = "TEXT")]
    pub task: String,
    /// Working directory for the new session (defaults to the project root).
    #[arg(long, value_name = "PATH")]
    pub cwd: Option<String>,
    /// Force the new session into a mode before the first prompt.
    #[arg(long = "session-mode", value_name = "MODE_ID")]
    pub session_mode: Option<String>,
    #[command(flatten)]
    pub endpoint: RemoteSessionEndpointArgs,
}

/// `sessions` — list | inspect | report | review | export | import | ...
#[derive(Debug, Args, Default)]
pub struct SessionsArgs {
    /// Session action. Available actions are projected by the parser.
    #[arg(default_value = "list")]
    pub action: String,
    /// Action target (session id / bundle path / run record / retention days).
    pub target: Option<String>,
    /// Confirm a destructive action (`clear`) without a prompt.
    #[arg(long, short = 'y')]
    pub yes: bool,
    /// Session to keep however old it is (`sweep` only). Repeat for more.
    #[arg(long, value_name = "SESSION_ID")]
    pub keep: Vec<String>,
    /// Output bundle path (`export`/`import`).
    #[arg(long, short = 'o')]
    pub out: Option<String>,
    /// Export mode: sanitized | local | replay-only.
    #[arg(long)]
    pub mode: Option<String>,
    /// SQLite event log included in `report`, or in the report reviewed by `review`.
    #[arg(long, value_name = "PATH")]
    pub events_db: Option<String>,
    /// UTF-8 review rubric passed unchanged to Harn (`review` only).
    #[arg(long, value_name = "PATH")]
    pub rubric: Option<String>,
    /// Model alias or provider/model selector passed unchanged to Harn (`review` only).
    #[arg(long, value_name = "MODEL")]
    pub model: Option<String>,
    /// Remaining args forwarded to the action.
    #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
    pub rest: Vec<String>,
}

/// Validated handler input reconstructed by a concrete command's projection.
/// Deliberately not `clap::Args`: this adapter cannot become a raw CLI bucket.
#[derive(Debug)]
pub struct ActionArgs {
    /// The action verb (subcommand-specific default applied by the handler).
    pub action: Option<String>,
    /// Arguments already accepted by the owning command parser.
    pub rest: Vec<String>,
}

/// Validated argv for existing handlers, with no independent parser contract.
#[derive(Debug)]
pub struct PassthroughArgs {
    pub args: Vec<String>,
}

/// Output-format flags shared by read-only status and context projections.
#[derive(Debug, Args)]
pub struct OutputArgs {
    /// Emit one JSON document.
    #[arg(long, conflicts_with_all = ["jsonl", "output"])]
    pub json: bool,
    /// Emit newline-delimited JSON.
    #[arg(long, conflicts_with = "output")]
    pub jsonl: bool,
    /// Select the structured output format.
    #[arg(long, value_parser = ["json", "jsonl"])]
    pub output: Option<String>,
}

impl OutputArgs {
    pub fn to_argv(&self) -> Vec<String> {
        if self.json {
            vec!["--json".to_string()]
        } else if self.jsonl {
            vec!["--jsonl".to_string()]
        } else if let Some(format) = &self.output {
            vec!["--output".to_string(), format.clone()]
        } else {
            Vec::new()
        }
    }
}

/// Import one local Harn pack with explicit trust and trigger controls.
#[derive(Debug, Args)]
pub struct ImportPackArgs {
    /// Local .harnpack bundle path.
    pub path: String,
    #[arg(long, conflicts_with = "remember_unsigned")]
    pub allow_unsigned: bool,
    #[arg(long)]
    pub remember_unsigned: bool,
    #[arg(long)]
    pub trigger_id: Option<String>,
    #[arg(long)]
    pub event_id: Option<String>,
}

impl ImportPackArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = vec![self.path.clone()];
        if self.allow_unsigned {
            args.push("--allow-unsigned".to_string());
        }
        if self.remember_unsigned {
            args.push("--remember-unsigned".to_string());
        }
        if let Some(value) = &self.trigger_id {
            args.extend(["--trigger-id".to_string(), value.clone()]);
        }
        if let Some(value) = &self.event_id {
            args.extend(["--event-id".to_string(), value.clone()]);
        }
        PassthroughArgs { args }
    }
}

/// Pull request locator, either one combined token or owner/repo plus number.
#[derive(Debug, Args)]
pub struct PrMonitorArgs {
    #[arg(required = true, num_args = 1..=2)]
    pub locator: Vec<String>,
}

impl PrMonitorArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        PassthroughArgs {
            args: self.locator.clone(),
        }
    }
}

/// An eval selector is accepted so the runner can return the typed
/// unserved-on-headless refusal instead of a parser error.
#[derive(Debug, Args)]
pub struct EvalArgs {
    pub selector: Option<String>,
    /// Request structured output; the command still returns an unserved refusal.
    #[arg(long)]
    pub json: bool,
}

/// A format request can accompany an unserved command and still receive the
/// typed product refusal instead of a generic argument-parser error.
#[derive(Debug, Args)]
pub struct UnservedArgs {
    #[arg(long)]
    pub json: bool,
}

/// `setup` flags. This surface's setup is the deterministic scan, so
/// `--scan-only` names the same work.
#[derive(Debug, Args)]
pub struct SetupArgs {
    #[arg(long)]
    pub scan_only: bool,
    #[arg(long)]
    pub json: bool,
}

/// Read or revoke remembered approval rules.
#[derive(Debug, Args)]
pub struct ApprovalsArgs {
    #[command(subcommand)]
    pub action: Option<ApprovalsAction>,
}

#[derive(Debug, Subcommand)]
pub enum ApprovalsAction {
    /// List remembered rules.
    #[command(alias = "ls")]
    List,
    /// Show the local approval command usage.
    Help,
    /// Revoke one remembered rule.
    #[command(aliases = ["remove", "rm"])]
    Revoke { rule_id: String },
}

impl ApprovalsArgs {
    pub fn to_action_args(&self) -> ActionArgs {
        match &self.action {
            None | Some(ApprovalsAction::List) => ActionArgs {
                action: Some("list".to_string()),
                rest: Vec::new(),
            },
            Some(ApprovalsAction::Help) => ActionArgs {
                action: Some("help".to_string()),
                rest: Vec::new(),
            },
            Some(ApprovalsAction::Revoke { rule_id }) => ActionArgs {
                action: Some("revoke".to_string()),
                rest: vec![rule_id.clone()],
            },
        }
    }
}

/// The canonical command inventory, in registry order, with summaries +
/// implementation status. Backs `help` and `commands`. Kept as data (not a
/// match) so both subcommands share one source of truth.
pub struct SubcommandInfo {
    pub name: &'static str,
    pub summary: &'static str,
    pub status: ImplStatus,
}

/// How completely a subcommand is ported in this Rust surface. Every
/// subcommand is now backed by a real handler — no `Stub` tier remains
/// (the local-agent-server `serve`/`attach` ports closed the last two, #1379).
///
/// This field describes how a subcommand **dispatches**, and nothing else.
/// In particular it says nothing about whether the subcommand records what it
/// changed: #6472 measured `approvals revoke` (`Implemented`) and
/// `permissions add` (`EngineDriven`) writing byte-identical on-disk
/// footprints, neither of them recorded. Audit coverage is the mutation
/// ledger's question — see [`burin_tui_util::mutation_receipt`] — so do not
/// read coverage off this enum.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImplStatus {
    /// Fully implemented natively in Rust.
    Implemented,
    /// Drives the in-process harn engine.
    EngineDriven,
    /// A thin `harn`-exec shim — delegates to a `.harn` pipeline or a native
    /// `harn` subcommand via `subcommands::harn_driver` (#1379 / #1331).
    HarnDelegated,
    /// Accepted by the parser, refused by the runner: the verb is performed by
    /// another projection of the product. `surface_disposition::UNSERVED`
    /// holds the reason and the alternative; the two lists must agree.
    Unserved,
}

impl ImplStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            ImplStatus::Implemented => "implemented",
            ImplStatus::EngineDriven => "engine-driven",
            ImplStatus::HarnDelegated => "harn-delegated",
            ImplStatus::Unserved => "unserved",
        }
    }
}

/// The full inventory. Single source of truth for `help` + `commands`.
pub const SUBCOMMANDS: &[SubcommandInfo] = &[
    info(
        "help",
        "Print usage + the subcommand inventory.",
        ImplStatus::Implemented,
    ),
    info(
        "version",
        "Print the CLI name + version.",
        ImplStatus::Implemented,
    ),
    info(
        "resolve-model",
        "Resolve a model selector to the provider route the run will use.",
        ImplStatus::Implemented,
    ),
    info(
        "echo",
        "Echo a task or stdin input stream.",
        ImplStatus::Implemented,
    ),
    info("agent", "Run one agent task.", ImplStatus::EngineDriven),
    info(
        "checkpoint",
        "Create, inspect, and safely restore Git checkpoints.",
        ImplStatus::Implemented,
    ),
    info(
        "attach",
        "Inspect and attach to a running local Harn Agents API server.",
        ImplStatus::Implemented,
    ),
    info(
        "agents",
        "Run and inspect agent jobs.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "approvals",
        "Audit and revoke remembered approval rules.",
        ImplStatus::Implemented,
    ),
    info(
        "check",
        "Run provider credential health checks.",
        ImplStatus::Implemented,
    ),
    info(
        "commands",
        "List the command inventory.",
        ImplStatus::Implemented,
    ),
    info(
        "channels",
        "Inspect channel emits, matches, batches.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "context",
        "Show repo context readiness and provenance.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "diagnose",
        "Diagnose local runtime configuration.",
        ImplStatus::Implemented,
    ),
    info(
        "env",
        "Scan or inspect the repo environment profile.",
        ImplStatus::Implemented,
    ),
    info("eval", "Run eval fixtures.", ImplStatus::Unserved),
    info(
        "gui",
        "Emit a Burin Code GUI handoff link.",
        ImplStatus::Implemented,
    ),
    info(
        "keys",
        "Manage provider credentials.",
        ImplStatus::Implemented,
    ),
    info(
        "import",
        "Import compatible agent config and skills from another tool.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "import-pack",
        "Import and run a trusted local .harnpack bundle.",
        ImplStatus::Implemented,
    ),
    info(
        "learn",
        "Manage learned skill proposals.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "librarian",
        "Manage prompt-librarian candidates.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "memory",
        "See and change what Burin learned about this project.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "merge-captain",
        "Run merge-captain supervision.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "path-metadata",
        "Read / write / enumerate path-scoped metadata.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "permissions",
        "View, explain, and edit Harn permission policy rules.",
        ImplStatus::EngineDriven,
    ),
    info(
        "persona",
        "Run persona supervision.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "preflight",
        "Run local preflight checks.",
        ImplStatus::Implemented,
    ),
    info(
        "plan-review",
        "Review an editable markdown plan.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "pr-monitor",
        "Monitor pull request health.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "triage",
        "Render a PR/issue triage feed report.",
        ImplStatus::Implemented,
    ),
    info(
        "repo-hud",
        "Preview Project HUD context lines and fact diagnostics.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "repl",
        "Run REPL-compatible commands.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "sandbox",
        "Run commands inside the agent's sandbox and report what they can reach.",
        ImplStatus::EngineDriven,
    ),
    info(
        "scan",
        "Scan the project workspace.",
        ImplStatus::EngineDriven,
    ),
    info(
        "serve",
        "Start the local Harn Agents API server for attachable clients.",
        ImplStatus::Implemented,
    ),
    info(
        "session",
        "Start, stop, steer, resume, or inspect one served ACP session.",
        ImplStatus::Implemented,
    ),
    info(
        "sessions",
        "List, inspect, report on, and exchange saved sessions; manage local history retention.",
        ImplStatus::Implemented,
    ),
    info(
        "setup",
        "Record the repository's checks and conventions for every agent session.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "status",
        "Inspect local project status.",
        ImplStatus::Implemented,
    ),
    info(
        "subagents",
        "Manage subagents under the current session.",
        ImplStatus::HarnDelegated,
    ),
    info(
        "teardown",
        "Remove generated local project state.",
        ImplStatus::Unserved,
    ),
    info(
        "workflow",
        "Inspect Harn workflows or crystallize project traces.",
        ImplStatus::HarnDelegated,
    ),
];

const fn info(name: &'static str, summary: &'static str, status: ImplStatus) -> SubcommandInfo {
    SubcommandInfo {
        name,
        summary,
        status,
    }
}

#[cfg(test)]
#[path = "cli_tests.rs"]
mod tests;
