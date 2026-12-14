//! `agent` arguments, split out of `cli.rs` at the file-length cap.

use burin_tui_permissions::permission_policy::approval_rung_names;
use clap::Args;

use crate::cli::ReasoningEffort;

/// `--approve` help, rendered from the one ladder that drives validation.
pub(crate) fn approve_long_help() -> String {
    let names = approval_rung_names().join(" | ");
    format!(
        "Approval rung: {names}. Defaults to `auto`; the interactive surfaces default to \
         `auto-review`. An unrecognized value is refused rather than resolved.\n\n\
         `auto-review` uses the `auto-edit` rule set and hands each `ask` to a reviewer \
         model first. Interactively, anything it declines is put to you; here, with nobody \
         to ask, a declined call is refused. `auto-edit` puts every `ask` to a person, so \
         a non-interactive run refuses them all. `never` answers every `ask` yes without \
         consulting anything; it still cannot lift the catastrophic floor."
    )
}

fn parse_max_spend_usd(raw: &str) -> Result<f64, String> {
    burin_tui_engine::parse_positive_usd(raw)
        .ok_or_else(|| format!("`{raw}` is not a positive USD amount"))
}

/// `--mode` when the caller names none.
pub(crate) const DEFAULT_MODE: &str = "agent";

/// `agent` — the key flags ported from `tui/src/headless/agent.ts`.
#[derive(Clone, Debug, Args)]
pub struct AgentArgs {
    /// Named environment sources or saved inputs to grant before the first turn.
    /// The file contains references and policies, never secret values.
    #[arg(long, value_name = "PATH")]
    pub session_inputs: Option<String>,
    /// Talk to your assistant: it plans, runs parallel workers, and remembers what you tell it. Works in --project or the current repository, otherwise in a private workspace.
    #[arg(long)]
    pub assistant: bool,
    /// The agent task. May also be given positionally.
    #[arg(long)]
    pub task: Option<String>,
    /// Materialize GitHub PR context with `gh` before running the task.
    #[arg(long, conflicts_with_all = ["from_diff", "from_issue"])]
    pub from_pr: Option<String>,
    /// Materialize a GitHub issue URL, owner/repo#number, or local-repository number before the turn.
    #[arg(long, conflicts_with_all = ["from_pr", "from_diff"])]
    pub from_issue: Option<String>,
    /// Review a unified diff on disk (or `-` for stdin) instead of a pull
    /// request. This is the before-you-push shape: the change exists locally
    /// and there is nothing for `--from-pr` to fetch.
    #[arg(long, value_name = "PATH")]
    pub from_diff: Option<String>,
    /// The pull request the reviewed diff belongs to, as `owner/repo#number`.
    ///
    /// `--from-pr` already knows this; `--from-diff` cannot, because a diff on
    /// disk carries no identity. Naming it here is what lets a review of a
    /// materialized diff still gather the author's recent work and the pull
    /// requests it overlaps, instead of reading the change in isolation.
    #[arg(long, value_name = "OWNER/REPO#N")]
    pub review_pr: Option<String>,
    /// Exact pull-request head represented by `--from-diff`.
    /// A materialized diff has no trustworthy revision identity of its own.
    /// Callers that attach it to `--review-pr` provide this event-bound SHA so
    /// receipts and prior-finding packets cannot drift to another PR head.
    #[arg(long, value_name = "SHA", requires_all = ["review_pr", "from_diff"])]
    pub review_head_sha: Option<String>,
    /// The revision the tree is read at before the change, for the file map
    /// the review is shown. Defaults to the merge base when absent.
    #[arg(long, value_name = "REV")]
    pub review_base_rev: Option<String>,
    /// Raw PR/issue comment that triggered this headless run.
    #[arg(long)]
    pub trigger_comment: Option<String>,
    /// Maximum PR diff bytes embedded in the generated task context.
    #[arg(long, default_value_t = burin_tui_util::github_pr_context::DEFAULT_MAX_DIFF_BYTES)]
    pub pr_context_max_diff_bytes: usize,
    /// What this run is for. Persisted as the session goal's objective with
    /// source `pipeline_input`, so later dispatch frames, the transcript, and
    /// eval forensics all read the operator's words rather than re-deriving an
    /// objective from the task text.
    #[arg(long)]
    pub goal: Option<String>,
    /// Prose acceptance note stored on the session goal set by `--goal`.
    /// Requires `--goal`; acceptance describes one goal and has nothing to
    /// attach to on its own.
    #[arg(long, requires = "goal")]
    pub goal_acceptance: Option<String>,
    /// The command that decides whether this run is green. Preflight and the
    /// agent turn share it, so Harn can expose `verify` and recognize a green
    /// run instead of inferring a verifier. Supersedes `BURIN_VERIFY_COMMAND`.
    #[arg(long)]
    pub verify_command: Option<String>,
    /// A command this run must pass before it ends. The agent is told about
    /// it, and at every stop Burin runs it in the workspace's sandbox and
    /// refuses the stop while it fails, showing the agent its output. The
    /// completion receipt records each check's result. Repeat for more checks.
    #[arg(long = "required-check", value_name = "COMMAND")]
    pub required_checks: Vec<String>,
    /// Whether this run must produce an executable, which decides whether the
    /// build preflight probes the linker before the run starts. Declared here
    /// when the task knows; otherwise it is derived from `--verify-command`'s
    /// shape, and the derivation is recorded as such in the preflight receipt.
    #[arg(long)]
    pub needs_link: Option<bool>,
    /// Where `--mode review` writes its findings receipt. Required by review
    /// mode: it is the whole deliverable, so a run that cannot write it fails.
    #[arg(long, value_name = "PATH")]
    pub receipt: Option<String>,
    /// Versioned open bot findings gathered before a review turn. Review mode
    /// uses these to emit an explicit resolution verdict for every prior
    /// fingerprint; omission is never treated as proof that a finding is fixed.
    #[arg(long, value_name = "PATH", requires = "receipt")]
    pub review_prior_findings: Option<String>,
    /// Model id / alias.
    #[arg(long, short = 'm')]
    pub model: Option<String>,
    /// Pipeline mode: `agent` works, `review` reports findings and cannot write.
    #[arg(long, default_value = DEFAULT_MODE)]
    pub mode: String,
    /// Approval rung. Defaults to `auto`; the interactive surfaces default to
    /// `auto-edit`, which needs a person to answer the asks it produces.
    #[arg(long, long_help = approve_long_help())]
    pub approve: Option<String>,
    /// Product confinement profile: `worktree` (default), `review`, or
    /// `unrestricted`. `worktree` scopes writes to the workspace and confines
    /// each child with the platform mechanism when the host provides one.
    ///
    /// `review` confines each child exactly as `worktree` does, which is a
    /// verifier's authority: run the project's own checks, write only the
    /// workspace, the temp directories and the toolchain caches, and read every
    /// declared read root without writing it. It is what `--mode review`
    /// resolves to on its own, so a review needs no flag.
    ///
    /// `unrestricted` removes OS confinement and workspace path scoping, so the
    /// agent runs with the operator's own authority. Harn preserves `HOME` and
    /// `PYTHONUSERBASE` under every profile. This flag is not implied by any
    /// approval mode: `--approve auto` decides who answers prompts, not whether
    /// the OS confines the process.
    #[arg(long)]
    pub sandbox_profile: Option<String>,
    /// Read an external directory without writing it, for this invocation only.
    /// Repeat for multiple roots. Relative paths are resolved against the project.
    #[arg(long = "read-root", value_name = "DIR")]
    pub read_roots: Vec<String>,
    /// How the command-steering list and the authorized-workspace envelope
    /// treat a command they would rather the agent expressed differently.
    ///
    /// `steer` is the default: a command matching the exploration steering list
    /// runs, leaving a receipt naming the tool the wrapper would have
    /// preferred, and a risk label that escapes the authorized envelope is
    /// approved with the escape recorded in the reason. There is no approval UI
    /// on this surface, so a refusal here was never a question anyone could
    /// answer.
    ///
    /// `strict` restores refusal on both. Harn's own command policy refuses
    /// under either value; this flag governs only Burin's two additional gates.
    #[arg(long)]
    pub command_policy: Option<String>,
    /// Stop the run once it has spent this many US dollars, exiting 1 with a
    /// `budget_exhausted` record. Overrides `BURIN_SPEND_LIMIT_USD` and the
    /// saved `/limit` for this run; it cannot raise a ceiling written in
    /// `agent.spendingLimits.maxCostUsd`.
    #[arg(long, value_name = "USD", value_parser = parse_max_spend_usd)]
    pub max_spend_usd: Option<f64>,
    /// Per-turn wall-clock timeout in seconds. This is the total budget cap.
    /// Defaults to 1800s.
    #[arg(long)]
    pub timeout: Option<u64>,
    /// Inactivity bound in seconds: the longest stretch with no frames the
    /// driver tolerates before declaring a stall, re-armed on every frame.
    /// Separate from (and clamped to) the wall-clock `--timeout`, and must be
    /// positive. Defaults to 300s. A tool call the agent issued emits no frames
    /// while it runs, so this bound is not what keeps a healthy long tool
    /// alive -- an outstanding call spends the window rather than the turn, and
    /// the wall clock is what ends one that never returns. This bound is for a
    /// frameless wedge with nothing running.
    #[arg(long)]
    pub inactivity_timeout: Option<u64>,
    /// Disable web tools.
    #[arg(long)]
    pub no_web: bool,
    /// Smart-escalation target model id/alias. When the cheap->frontier
    /// verification-escalation ladder is active for the run
    /// (`--flag agent.stop_policy=escalate_single` or `BURIN_SMART_ESCALATION`),
    /// the loop switches to this model after repeated failed verifications.
    /// Absent, the Harn pipeline derives the target from the provider catalog
    /// (the next-stronger keyed model; lib/runtime/smart-escalation.harn).
    /// Also settable via `BURIN_SMART_MODEL`.
    #[arg(long)]
    pub smart_model: Option<String>,
    /// Provider for `--smart-model` (when the model id is ambiguous across
    /// providers). Also settable via `BURIN_SMART_PROVIDER`.
    #[arg(long)]
    pub smart_provider: Option<String>,
    /// Harn tool-call format for the smart-escalation target. Absent, it is
    /// taken from the catalog. Also settable via `BURIN_SMART_TOOL_FORMAT`.
    #[arg(long)]
    pub smart_tool_format: Option<String>,
    /// Enable extended thinking.
    #[arg(long)]
    pub thinking: bool,
    /// Pin model reasoning effort; absent leaves Harn's automatic policy in control.
    #[arg(long, value_enum)]
    pub effort: Option<ReasoningEffort>,
    /// Dry run — plan without executing tools.
    #[arg(long)]
    pub dry_run: bool,
    /// Create a hidden Git snapshot before the run so the whole run can be reverted.
    #[arg(long)]
    pub checkpoint: bool,
    /// Replay deterministic LLM responses from a JSONL fixture.
    #[arg(long, conflicts_with = "llm_mock_record")]
    pub llm_mock: Option<String>,
    /// Record provider responses into a replay JSONL fixture.
    #[arg(long, conflicts_with = "llm_mock")]
    pub llm_mock_record: Option<String>,
    /// Agent Studio: record a branchable run tape of this task into DIR.
    /// DIR must not already exist. The project is copied first and the agent
    /// works in that copy, so a branch can restore the same starting files.
    /// The recording keeps prompts, model replies and every file the agent
    /// reads, unredacted, so check it before you share it.
    #[arg(long, value_name = "DIR", conflicts_with_all = ["llm_mock", "llm_mock_record"])]
    pub record_tape: Option<String>,
    /// Agent Studio: rerun the task recorded in the Studio run directory DIR.
    /// Model calls before the first one a prompt edit changes are served from
    /// the recording and verified; the rest run live.
    #[arg(long, value_name = "DIR", conflicts_with_all = ["llm_mock", "llm_mock_record"])]
    pub branch_from: Option<String>,
    /// Prompt edits for `--branch-from`: a JSON array of Harn source edits.
    #[arg(long, value_name = "PATH", requires = "branch_from")]
    pub prompt_edits: Option<String>,
    /// Serve exactly N recorded model calls instead of planning from the edits.
    #[arg(long, value_name = "N", requires = "branch_from")]
    pub live_after: Option<u64>,
    /// Fail if the turn reaches an LLM/mock attempt but records zero tool-call events.
    #[arg(long)]
    pub require_tool_call_events: bool,
    /// Declared mid-run user control events, as inline JSON or `@path`:
    /// `[{"afterToolCalls": 2, "kind": "stop"}]`,
    /// `[{"afterToolCalls": 1, "kind": "steer", "text": "switch to X"}]`.
    /// `queue` sends `session/prompt` with `delivery: "queue"`: a follow-up
    /// Harn runs as its own turn once the running one ends, inside this run.
    ///
    /// `stop` withdraws pending steers and sends ACP `session/cancel`; `steer`
    /// sends ACP `session/prompt` with `delivery: "steer"` — the same frames
    /// the TUI sends for Esc and for a composer submit during a live turn. The
    /// trigger is the count of tool calls that have SETTLED, so the placement
    /// is deterministic under a `--llm-mock` fixture. Receipts land in
    /// `--print-json` as `control_events: { fired, unfired }`; a steer's
    /// `delivery` says whether Harn inserted it.
    #[arg(long)]
    pub control_events: Option<String>,
    /// Bind a control socket at PATH so another process can stop, steer, or
    /// read the status of this run while it is still going.
    ///
    /// The socket carries the same ACP frames the TUI keyboard emits —
    /// `session/cancel` for a stop, `session/prompt` with `delivery: "steer"`
    /// for a steer, answered once Harn inserts it — plus `session/list` for
    /// typed status. Drive it with
    /// `burin headless session <status|stop|steer> <SESSION_ID>
    /// --control-socket PATH`. Unix only; the run refuses to start if the path
    /// is already served by a live run. Receipts land in `--print-json` as
    /// `control_events.fired` entries with `source: "remote"`.
    #[arg(long, value_name = "PATH")]
    pub control_socket: Option<String>,
    /// Seconds an approval waits for the control-socket controller before it is refused (default 300). With a socket bound, an approval your rules ask for is listed in the status as `pendingAsks`; answer it with a JSON-RPC response whose `id` is its `requestId` and whose result is `{"outcome": "allow"}` to run that one call once. Anything else refuses it.
    #[arg(
        long,
        value_name = "SECONDS",
        requires = "control_socket",
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub ask_timeout: Option<u64>,
    /// Stop this run when the process that launched it exits. The launcher keeps this run's standard input open; when it closes, because the launcher exited or was killed, the run stops as if its controller had sent a stop. The worker pool launches every worker this way, so no worker outlives its coordinator.
    #[arg(long, requires = "control_socket")]
    pub exit_with_controller: bool,
    /// Positional task words (joined when `--task` is absent).
    #[arg(trailing_var_arg = true)]
    pub rest: Vec<String>,
}
