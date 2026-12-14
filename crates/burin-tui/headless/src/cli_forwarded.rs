//! Typed argument contracts for headless commands whose execution is delegated.
//!
//! These structs are the clap boundary. Handlers may still forward the
//! normalized argv to Harn, but no command can silently consume an unknown
//! flag through a generic trailing-args bucket.

use clap::{Args, Subcommand};

use crate::cli::{ActionArgs, PassthroughArgs};

/// Import compatible agent configuration from a named source tool.
#[derive(Debug, Args)]
pub struct ImportArgs {
    /// Source tool, such as `claude` or `opencode`.
    pub source: String,
    /// Preview the import. The current pipeline reports an empty preview.
    #[arg(long)]
    pub dry_run: bool,
}

impl ImportArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = vec![self.source.clone()];
        if self.dry_run {
            args.push("--dry-run".to_string());
        }
        PassthroughArgs { args }
    }
}

/// Preview the Project HUD context block for one directory.
#[derive(Debug, Args)]
pub struct RepoHudArgs {
    /// Action to perform.
    #[arg(value_parser = ["preview"], default_value = "preview")]
    pub action: String,
    /// Directory to inspect (defaults to the project root).
    pub directory: Option<String>,
    /// Fact-detail level.
    #[arg(long, value_parser = ["off", "deterministic", "stored_facts", "path_scoped"])]
    pub level: Option<String>,
    /// Maximum number of facts to include.
    #[arg(long)]
    pub entry_limit: Option<u32>,
    /// Maximum rendered line budget.
    #[arg(long)]
    pub line_budget: Option<u32>,
}

/// Output flags accepted by the Harn-delegated management commands.
#[derive(Debug, Args)]
pub struct ManagementOutputArgs {
    #[arg(long, global = true, conflicts_with_all = ["jsonl", "output"])]
    pub json: bool,
    #[arg(long, global = true, conflicts_with = "output")]
    pub jsonl: bool,
    #[arg(long, global = true, value_parser = ["text", "json", "jsonl"])]
    pub output: Option<String>,
}

impl ManagementOutputArgs {
    fn append_to(&self, args: &mut Vec<String>) {
        if self.json {
            args.push("--json".to_string());
        } else if self.jsonl {
            args.push("--jsonl".to_string());
        } else if let Some(output) = &self.output {
            args.extend(["--output".to_string(), output.clone()]);
        }
    }
}

/// Manage learned skill proposals.
#[derive(Debug, Args)]
pub struct LearnArgs {
    #[command(flatten)]
    pub output: ManagementOutputArgs,
    #[command(subcommand)]
    pub action: Option<LearnAction>,
}

#[derive(Debug, Subcommand)]
pub enum LearnAction {
    Status,
    #[command(alias = "ls")]
    List,
    #[command(alias = "crystallize")]
    Curate,
    Accept {
        id: String,
    },
    Reject {
        id: String,
    },
    #[command(alias = "enable")]
    On,
    #[command(alias = "disable")]
    Off,
}

impl LearnArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = match &self.action {
            None | Some(LearnAction::Status) => vec!["status".to_string()],
            Some(LearnAction::List) => vec!["list".to_string()],
            Some(LearnAction::Curate) => vec!["curate".to_string()],
            Some(LearnAction::Accept { id }) => vec!["accept".to_string(), id.clone()],
            Some(LearnAction::Reject { id }) => vec!["reject".to_string(), id.clone()],
            Some(LearnAction::On) => vec!["on".to_string()],
            Some(LearnAction::Off) => vec!["off".to_string()],
        };
        self.output.append_to(&mut args);
        PassthroughArgs { args }
    }
}

/// See and change what Burin learned about this project.
#[derive(Debug, Args)]
pub struct MemoryArgs {
    #[command(flatten)]
    pub output: ManagementOutputArgs,
    #[command(subcommand)]
    pub action: Option<MemoryAction>,
}

#[derive(Debug, Subcommand)]
pub enum MemoryAction {
    /// List every memory with where it came from and when it was last used.
    #[command(alias = "ls")]
    List {
        #[arg(long, value_parser = ["project", "user"])]
        scope: Option<String>,
        #[arg(long, value_parser = ["accepted", "pending", "rejected"])]
        status: Option<String>,
    },
    /// Remember a rule in your own words.
    Add {
        #[arg(long, value_parser = ["project", "user"])]
        scope: Option<String>,
        #[arg(long)]
        pin: bool,
        #[arg(required = true, num_args = 1..)]
        text: Vec<String>,
    },
    /// Forget a memory. Burin will not use or re-learn it.
    Forget { id: String },
    /// Let a pending memory steer the agent.
    Accept { id: String },
    /// Keep a memory out of the prompt.
    Reject { id: String },
}

impl MemoryArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = match &self.action {
            None => vec!["list".to_string()],
            Some(MemoryAction::List { scope, status }) => {
                let mut args = vec!["list".to_string()];
                if let Some(scope) = scope {
                    args.extend(["--scope".to_string(), scope.clone()]);
                }
                if let Some(status) = status {
                    args.extend(["--status".to_string(), status.clone()]);
                }
                args
            }
            Some(MemoryAction::Add { scope, pin, text }) => {
                let mut args = vec!["add".to_string()];
                if let Some(scope) = scope {
                    args.extend(["--scope".to_string(), scope.clone()]);
                }
                if *pin {
                    args.push("--pin".to_string());
                }
                args.extend(text.iter().cloned());
                args
            }
            Some(MemoryAction::Forget { id }) => vec!["forget".to_string(), id.clone()],
            Some(MemoryAction::Accept { id }) => vec!["accept".to_string(), id.clone()],
            Some(MemoryAction::Reject { id }) => vec!["reject".to_string(), id.clone()],
        };
        self.output.append_to(&mut args);
        PassthroughArgs { args }
    }
}

/// Manage prompt-librarian candidates in the Harn session store.
#[derive(Debug, Args)]
pub struct LibrarianArgs {
    #[command(flatten)]
    pub output: ManagementOutputArgs,
    #[command(subcommand)]
    pub action: Option<LibrarianAction>,
}

#[derive(Debug, Subcommand)]
pub enum LibrarianAction {
    Stats,
    Refresh,
    List,
    Accept { id: String },
    Reject { id: String },
    OptOut { id: String },
    OptIn { id: String },
    Export,
    Wipe,
}

impl LibrarianArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = match &self.action {
            None | Some(LibrarianAction::Stats) => vec!["stats".to_string()],
            Some(LibrarianAction::Refresh) => vec!["refresh".to_string()],
            Some(LibrarianAction::List) => vec!["list".to_string()],
            Some(LibrarianAction::Accept { id }) => vec!["accept".to_string(), id.clone()],
            Some(LibrarianAction::Reject { id }) => vec!["reject".to_string(), id.clone()],
            Some(LibrarianAction::OptOut { id }) => vec!["opt-out".to_string(), id.clone()],
            Some(LibrarianAction::OptIn { id }) => vec!["opt-in".to_string(), id.clone()],
            Some(LibrarianAction::Export) => vec!["export".to_string()],
            Some(LibrarianAction::Wipe) => vec!["wipe".to_string()],
        };
        self.output.append_to(&mut args);
        PassthroughArgs { args }
    }
}

/// Manage the local provider credential store.
#[derive(Debug, Args)]
pub struct KeysArgs {
    #[command(flatten)]
    pub output: ManagementOutputArgs,
    #[command(subcommand)]
    pub action: Option<KeysAction>,
}

#[derive(Debug, Subcommand)]
pub enum KeysAction {
    #[command(alias = "status")]
    List,
    Get {
        provider: String,
    },
    #[command(alias = "add")]
    Set {
        provider: String,
        /// Name of the environment variable containing the new credential.
        #[arg(long)]
        from_env: String,
    },
    #[command(aliases = ["clear", "remove"])]
    Delete {
        provider: String,
    },
}

impl KeysArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = match &self.action {
            None | Some(KeysAction::List) => vec!["list".to_string()],
            Some(KeysAction::Get { provider }) => vec!["get".to_string(), provider.clone()],
            Some(KeysAction::Set { provider, from_env }) => vec![
                "set".to_string(),
                provider.clone(),
                "--from-env".to_string(),
                from_env.clone(),
            ],
            Some(KeysAction::Delete { provider }) => vec!["delete".to_string(), provider.clone()],
        };
        self.output.append_to(&mut args);
        PassthroughArgs { args }
    }
}

/// Inspect or emit session channel events.
#[derive(Debug, Args)]
pub struct ChannelsArgs {
    #[arg(long, global = true)]
    pub json: bool,
    #[command(subcommand)]
    pub action: Option<ChannelsAction>,
}

#[derive(Debug, Subcommand)]
pub enum ChannelsAction {
    #[command(alias = "ls")]
    List {
        #[arg(long)]
        session: Option<String>,
        #[arg(long)]
        limit: Option<u32>,
    },
    #[command(alias = "show")]
    Inspect {
        handle: String,
        #[arg(long)]
        session: Option<String>,
    },
    Emit {
        name: String,
        #[arg(long)]
        payload: String,
    },
}

impl ChannelsArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = match &self.action {
            None | Some(ChannelsAction::List { .. }) => vec!["list".to_string()],
            Some(ChannelsAction::Inspect { handle, .. }) => {
                vec!["inspect".to_string(), handle.clone()]
            }
            Some(ChannelsAction::Emit { name, payload }) => vec![
                "emit".to_string(),
                name.clone(),
                "--payload".to_string(),
                payload.clone(),
            ],
        };
        match &self.action {
            Some(ChannelsAction::List { session, limit }) => {
                if let Some(session) = session {
                    args.extend(["--session".to_string(), session.clone()]);
                }
                if let Some(limit) = limit {
                    args.extend(["--limit".to_string(), limit.to_string()]);
                }
            }
            Some(ChannelsAction::Inspect {
                session: Some(session),
                ..
            }) => args.extend(["--session".to_string(), session.clone()]),
            _ => {}
        }
        if self.json {
            args.push("--json".to_string());
        }
        PassthroughArgs { args }
    }
}

/// Inspect or control delegated workers in the active session.
#[derive(Debug, Args)]
pub struct SubagentsArgs {
    #[command(subcommand)]
    pub action: Option<SubagentsAction>,
}

#[derive(Debug, Subcommand)]
pub enum SubagentsAction {
    List {
        #[arg(long, value_parser = ["all", "running", "suspended"])]
        status: Option<String>,
        #[arg(long)]
        session: Option<String>,
    },
    Pause {
        handle: String,
        #[arg(long)]
        reason: Option<String>,
    },
    Resume {
        handle: String,
        #[arg(long)]
        input: Option<String>,
        #[arg(long)]
        no_continue_transcript: bool,
    },
    Cancel {
        handle: String,
        #[arg(long)]
        reason: Option<String>,
    },
    #[command(alias = "graceful-stop")]
    Stop {
        handle: String,
        #[arg(long)]
        reason: Option<String>,
        #[arg(long)]
        hard: bool,
    },
    Inspect {
        handle: String,
    },
}

impl SubagentsArgs {
    pub fn to_action_args(&self) -> ActionArgs {
        let (action, mut rest) = match &self.action {
            None | Some(SubagentsAction::List { .. }) => ("list", Vec::new()),
            Some(SubagentsAction::Pause { handle, .. }) => ("pause", vec![handle.clone()]),
            Some(SubagentsAction::Resume { handle, .. }) => ("resume", vec![handle.clone()]),
            Some(SubagentsAction::Cancel { handle, .. }) => ("cancel", vec![handle.clone()]),
            Some(SubagentsAction::Stop { handle, .. }) => ("stop", vec![handle.clone()]),
            Some(SubagentsAction::Inspect { handle }) => ("inspect", vec![handle.clone()]),
        };
        match &self.action {
            Some(SubagentsAction::List { status, session }) => {
                if let Some(status) = status {
                    rest.extend(["--status".to_string(), status.clone()]);
                }
                if let Some(session) = session {
                    rest.extend(["--session".to_string(), session.clone()]);
                }
            }
            Some(SubagentsAction::Pause { reason, .. })
            | Some(SubagentsAction::Cancel { reason, .. }) => {
                if let Some(reason) = reason {
                    rest.extend(["--reason".to_string(), reason.clone()]);
                }
            }
            Some(SubagentsAction::Resume {
                input,
                no_continue_transcript,
                ..
            }) => {
                if let Some(input) = input {
                    rest.extend(["--input".to_string(), input.clone()]);
                }
                if *no_continue_transcript {
                    rest.push("--no-continue-transcript".to_string());
                }
            }
            Some(SubagentsAction::Stop { reason, hard, .. }) => {
                if let Some(reason) = reason {
                    rest.extend(["--reason".to_string(), reason.clone()]);
                }
                if *hard {
                    rest.push("--hard".to_string());
                }
            }
            _ => {}
        }
        ActionArgs {
            action: Some(action.to_string()),
            rest,
        }
    }
}

/// Start a local Harn Agents API or ACP WebSocket server.
#[derive(Debug, Args)]
pub struct ServeArgs {
    #[arg(long)]
    pub bind: Option<String>,
    #[arg(long)]
    pub api_key: Option<String>,
    #[arg(long)]
    pub public_url: Option<String>,
    #[arg(long)]
    pub pipeline: Option<String>,
    #[arg(
        long,
        value_parser = ["agents-api", "api", "harn-agents-api-sse", "acp-websocket", "websocket", "ws"]
    )]
    pub transport: Option<String>,
    /// Environment the session's commands see when an ACP client does not
    /// choose one, as a standard editor never does. Defaults to `inherited`,
    /// the policy Burin's own clients send.
    #[arg(long, value_parser = ["inherited", "isolated"])]
    pub session_environment: Option<String>,
    #[arg(long)]
    pub json: bool,
    #[arg(long)]
    pub dry_run: bool,
    #[arg(long)]
    pub no_auth: bool,
    #[arg(long)]
    pub no_web: bool,
    #[arg(long, hide = true)]
    pub runtime_child: bool,
    /// Accepted for legacy parity; the browser console is not served here.
    #[arg(long)]
    pub web_bind: Option<String>,
    /// Accepted for legacy parity; the browser console is not served here.
    #[arg(long)]
    pub web_url: Option<String>,
}

impl ServeArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = Vec::new();
        for (flag, value) in [
            ("--bind", &self.bind),
            ("--api-key", &self.api_key),
            ("--public-url", &self.public_url),
            ("--pipeline", &self.pipeline),
            ("--transport", &self.transport),
            ("--session-environment", &self.session_environment),
            ("--web-bind", &self.web_bind),
            ("--web-url", &self.web_url),
        ] {
            if let Some(value) = value {
                args.extend([flag.to_string(), value.clone()]);
            }
        }
        for (flag, enabled) in [
            ("--json", self.json),
            ("--dry-run", self.dry_run),
            ("--no-auth", self.no_auth),
            ("--no-web", self.no_web),
            ("--runtime-child", self.runtime_child),
        ] {
            if enabled {
                args.push(flag.to_string());
            }
        }
        PassthroughArgs { args }
    }
}

/// Attach to a local Harn Agents API server.
#[derive(Debug, Args)]
pub struct AttachArgs {
    /// Server base URL, when not supplied by --url or the project marker.
    pub server_url: Option<String>,
    #[arg(long)]
    pub json: bool,
    #[arg(long)]
    pub wait: bool,
    #[arg(long)]
    pub url: Option<String>,
    #[arg(long)]
    pub api_key: Option<String>,
    #[arg(long)]
    pub session: Option<String>,
    #[arg(long)]
    pub task: Option<String>,
    #[arg(long)]
    pub timeout_ms: Option<u64>,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub remote: bool,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub include_payload: bool,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub no_include_payload: bool,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub websocket: bool,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub sse: bool,
    /// Legacy compatibility flag; it does not change attachment behavior.
    #[arg(long)]
    pub streamable_http: bool,
    /// Legacy compatibility value; it does not change attachment behavior.
    #[arg(long)]
    pub share: Option<String>,
    /// Legacy compatibility value; it does not change attachment behavior.
    #[arg(long)]
    pub viewer_role: Option<String>,
    /// Legacy compatibility value; it does not change attachment behavior.
    #[arg(long)]
    pub requested_role: Option<String>,
    /// Legacy compatibility value; it does not change attachment behavior.
    #[arg(long)]
    pub transport: Option<String>,
}

impl AttachArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = Vec::new();
        if let Some(url) = &self.server_url {
            args.push(url.clone());
        }
        for (flag, value) in [
            ("--url", &self.url),
            ("--api-key", &self.api_key),
            ("--session", &self.session),
            ("--task", &self.task),
            ("--share", &self.share),
            ("--viewer-role", &self.viewer_role),
            ("--requested-role", &self.requested_role),
            ("--transport", &self.transport),
        ] {
            if let Some(value) = value {
                args.extend([flag.to_string(), value.clone()]);
            }
        }
        if let Some(value) = self.timeout_ms {
            args.extend(["--timeout-ms".to_string(), value.to_string()]);
        }
        for (flag, enabled) in [
            ("--json", self.json),
            ("--wait", self.wait),
            ("--remote", self.remote),
            ("--include-payload", self.include_payload),
            ("--no-include-payload", self.no_include_payload),
            ("--websocket", self.websocket),
            ("--sse", self.sse),
            ("--streamable-http", self.streamable_http),
        ] {
            if enabled {
                args.push(flag.to_string());
            }
        }
        PassthroughArgs { args }
    }
}

/// Create a typed handoff link for the macOS editor.
#[derive(Debug, Args)]
pub struct GuiArgs {
    /// Optional `open` verb and file path, in that order.
    #[arg(num_args = 0..=2)]
    pub location: Vec<String>,
    #[arg(long, short = 'f')]
    pub file: Option<String>,
    #[arg(long, short = 'l')]
    pub line: Option<u32>,
    #[arg(long, short = 'c', alias = "col")]
    pub column: Option<u32>,
    #[arg(long, alias = "start-line")]
    pub selection_start_line: Option<u32>,
    #[arg(long, aliases = ["start-column", "start-col"])]
    pub selection_start_column: Option<u32>,
    #[arg(long, alias = "end-line")]
    pub selection_end_line: Option<u32>,
    #[arg(long, aliases = ["end-column", "end-col"])]
    pub selection_end_column: Option<u32>,
    #[arg(long)]
    pub session: Option<String>,
    #[arg(long)]
    pub summary: Option<String>,
}

impl GuiArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = self.location.clone();
        for (flag, value) in [
            ("--file", &self.file),
            ("--session", &self.session),
            ("--summary", &self.summary),
        ] {
            if let Some(value) = value {
                args.extend([flag.to_string(), value.clone()]);
            }
        }
        for (flag, value) in [
            ("--line", self.line),
            ("--column", self.column),
            ("--selection-start-line", self.selection_start_line),
            ("--selection-start-column", self.selection_start_column),
            ("--selection-end-line", self.selection_end_line),
            ("--selection-end-column", self.selection_end_column),
        ] {
            if let Some(value) = value {
                args.extend([flag.to_string(), value.to_string()]);
            }
        }
        PassthroughArgs { args }
    }
}

/// View and edit the local permission policy through declared actions.
#[derive(Debug, Args)]
pub struct PermissionsArgs {
    #[command(subcommand)]
    pub action: Option<PermissionsAction>,
}

#[derive(Debug, Subcommand)]
pub enum PermissionsAction {
    List {
        #[arg(long, value_parser = ["user", "workspace"])]
        layer: Option<String>,
        #[arg(long)]
        approval_mode: Option<String>,
    },
    Add {
        #[arg(value_parser = ["allow", "ask", "deny"])]
        decision: String,
        #[arg(long, value_parser = ["user", "workspace"])]
        layer: Option<String>,
        #[arg(long)]
        id: Option<String>,
        #[arg(long)]
        reason: Option<String>,
        #[command(flatten)]
        matcher: Box<PermissionMatcherArgs>,
    },
    #[command(alias = "rm")]
    Remove {
        rule_id: String,
        #[arg(long, value_parser = ["user", "workspace"])]
        layer: Option<String>,
    },
    Explain {
        #[arg(long)]
        approval_mode: Option<String>,
        #[arg(long)]
        tool: Option<String>,
        #[arg(long)]
        tool_kind: Option<String>,
        #[arg(long)]
        side_effect: Option<String>,
        #[arg(long)]
        path: Option<String>,
        #[arg(long)]
        command: Option<String>,
        #[arg(long)]
        url: Option<String>,
    },
    Validate,
    Trust {
        #[arg(long, alias = "list", conflicts_with_all = ["revoke", "forget"])]
        show: bool,
        #[arg(long, alias = "untrust", conflicts_with = "forget")]
        revoke: bool,
        #[arg(long)]
        forget: bool,
    },
    ImportOpencode {
        #[arg(long)]
        dry_run: bool,
        #[arg(long, value_parser = ["user", "workspace"])]
        layer: Option<String>,
        #[arg(long)]
        path: Option<String>,
    },
    /// Let the agent read one directory outside the workspace, never write it.
    AddReadRoot {
        /// The directory. Stored canonical in the user policy's `external_roots`.
        dir: String,
    },
    /// Withdraw a directory granted with `add-read-root`.
    RemoveReadRoot {
        dir: String,
    },
}

/// Matchers accepted by `permissions add`.
#[derive(Debug, Args)]
pub struct PermissionMatcherArgs {
    #[arg(long)]
    tool: Option<String>,
    #[arg(long)]
    tool_kind: Option<String>,
    #[arg(long)]
    side_effect: Option<String>,
    #[arg(long)]
    path: Option<String>,
    #[arg(long)]
    command: Option<String>,
    #[arg(long)]
    url: Option<String>,
    #[arg(long)]
    domain: Option<String>,
    #[arg(long)]
    mcp_server: Option<String>,
    #[arg(long)]
    mcp_tool: Option<String>,
    #[arg(long)]
    env_mode: Option<String>,
}

fn append_option(args: &mut Vec<String>, flag: &str, value: &Option<String>) {
    if let Some(value) = value {
        args.extend([flag.to_string(), value.clone()]);
    }
}

impl PermissionMatcherArgs {
    fn append_to(&self, args: &mut Vec<String>) {
        for (flag, value) in [
            ("--tool", &self.tool),
            ("--tool-kind", &self.tool_kind),
            ("--side-effect", &self.side_effect),
            ("--path", &self.path),
            ("--command", &self.command),
            ("--url", &self.url),
            ("--domain", &self.domain),
            ("--mcp-server", &self.mcp_server),
            ("--mcp-tool", &self.mcp_tool),
            ("--env-mode", &self.env_mode),
        ] {
            append_option(args, flag, value);
        }
    }
}

impl PermissionsArgs {
    pub fn to_action_args(&self) -> ActionArgs {
        let (action, mut rest) = match &self.action {
            None | Some(PermissionsAction::List { .. }) => ("list", Vec::new()),
            Some(PermissionsAction::Add { decision, .. }) => ("add", vec![decision.clone()]),
            Some(PermissionsAction::Remove { rule_id, .. }) => ("remove", vec![rule_id.clone()]),
            Some(PermissionsAction::Explain { .. }) => ("explain", Vec::new()),
            Some(PermissionsAction::Validate) => ("validate", Vec::new()),
            Some(PermissionsAction::Trust { .. }) => ("trust", Vec::new()),
            Some(PermissionsAction::ImportOpencode { .. }) => ("import-opencode", Vec::new()),
            Some(PermissionsAction::AddReadRoot { dir }) => ("add-read-root", vec![dir.clone()]),
            Some(PermissionsAction::RemoveReadRoot { dir }) => {
                ("remove-read-root", vec![dir.clone()])
            }
        };
        match &self.action {
            Some(PermissionsAction::List {
                layer,
                approval_mode,
            }) => {
                append_option(&mut rest, "--layer", layer);
                append_option(&mut rest, "--approval-mode", approval_mode);
            }
            Some(PermissionsAction::Add {
                layer,
                id,
                reason,
                matcher,
                ..
            }) => {
                append_option(&mut rest, "--layer", layer);
                append_option(&mut rest, "--id", id);
                append_option(&mut rest, "--reason", reason);
                matcher.append_to(&mut rest);
            }
            Some(PermissionsAction::Remove { layer, .. }) => {
                append_option(&mut rest, "--layer", layer);
            }
            Some(PermissionsAction::Explain {
                approval_mode,
                tool,
                tool_kind,
                side_effect,
                path,
                command,
                url,
            }) => {
                append_option(&mut rest, "--approval-mode", approval_mode);
                append_option(&mut rest, "--tool", tool);
                append_option(&mut rest, "--tool-kind", tool_kind);
                append_option(&mut rest, "--side-effect", side_effect);
                append_option(&mut rest, "--path", path);
                append_option(&mut rest, "--command", command);
                append_option(&mut rest, "--url", url);
            }
            Some(PermissionsAction::Trust {
                show,
                revoke,
                forget,
            }) => {
                if *show {
                    rest.push("--show".to_string());
                }
                if *revoke {
                    rest.push("--revoke".to_string());
                }
                if *forget {
                    rest.push("--forget".to_string());
                }
            }
            Some(PermissionsAction::ImportOpencode {
                dry_run,
                layer,
                path,
            }) => {
                if *dry_run {
                    rest.push("--dry-run".to_string());
                }
                append_option(&mut rest, "--layer", layer);
                append_option(&mut rest, "--path", path);
            }
            _ => {}
        }
        ActionArgs {
            action: Some(action.to_string()),
            rest,
        }
    }
}

impl RepoHudArgs {
    pub fn to_passthrough(&self) -> PassthroughArgs {
        let mut args = vec![self.action.clone()];
        if let Some(directory) = &self.directory {
            args.push(directory.clone());
        }
        if let Some(level) = &self.level {
            args.extend(["--level".to_string(), level.clone()]);
        }
        if let Some(limit) = self.entry_limit {
            args.extend(["--entry-limit".to_string(), limit.to_string()]);
        }
        if let Some(budget) = self.line_budget {
            args.extend(["--line-budget".to_string(), budget.to_string()]);
        }
        PassthroughArgs { args }
    }
}
