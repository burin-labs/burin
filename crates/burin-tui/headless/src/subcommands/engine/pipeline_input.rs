//! What this headless run injects into the Harn pipeline's input.
//!
//! The module's whole surface is [`agent_pipeline_input_overlay`]; everything
//! else here is the policy behind it. That policy is worth one owner because it
//! reconciles three separate operator vocabularies — CLI flags, the
//! `BURIN_SMART_*` env names, and the eval-surface `BURIN_EVAL_SMART_*` aliases —
//! into the single typed map the agent turn is started with. It also projects
//! the already-resolved Rust watchdog budget into Harn's cooperative deadline.
//!
//! The deliberate non-goal: this module does NOT decide whether escalation is
//! armed, rank, or choose a target. It passes an operator's explicit pin through
//! verbatim and otherwise injects nothing, leaving those decisions to Harn's
//! `lib/runtime/smart-escalation.harn`.

use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use super::AgentTurnTimeouts;
use burin_tui_util::{
    github_pr_context::GitHubPrContext,
    review_repo_context::{changed_files_from_diff, parse_review_pr},
};

use crate::cli::AgentArgs;
use crate::model_resolve::ResolvedModel;
use crate::session_goal_input::SessionGoalInput;

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum ReviewDiffStatus {
    Complete,
    Truncated,
    Unavailable,
}

/// Measured transport, not a claim that a model reviewed the supplied source.
#[derive(Serialize)]
struct ReviewDiffCompleteness {
    status: ReviewDiffStatus,
    whole_bytes: Option<usize>,
    served_bytes: Option<usize>,
    reason: &'static str,
}

impl ReviewDiffCompleteness {
    fn measured(context: Option<&GitHubPrContext>) -> Self {
        let Some((context, whole_diff)) =
            context.and_then(|context| context.whole_diff.as_deref().map(|whole| (context, whole)))
        else {
            return Self {
                status: ReviewDiffStatus::Unavailable,
                whole_bytes: None,
                served_bytes: None,
                reason: "the diff source is unavailable",
            };
        };
        let (status, reason) = if whole_diff == context.diff {
            (ReviewDiffStatus::Complete, "")
        } else if whole_diff.starts_with(&context.diff) {
            (
                ReviewDiffStatus::Truncated,
                "the prompt carries only a prefix of the patch",
            )
        } else {
            (
                ReviewDiffStatus::Unavailable,
                "the served diff is not a prefix of the complete patch",
            )
        };
        Self {
            status,
            whole_bytes: Some(whole_diff.len()),
            served_bytes: Some(context.diff.len()),
            reason,
        }
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct PriorReviewFinding {
    fingerprint: String,
    thread_ids: Vec<String>,
    file: String,
    body: String,
    /// The command the raising review recorded, which this head re-runs.
    evidence_command: String,
    original_heads: Vec<String>,
    /// The author's latest reply on the thread, absent when nobody has
    /// answered. Optional so a packet from a gatherer that predates the field
    /// still decodes: the review runs the merge base's binary against the
    /// head's pipelines and gatherer, so the two sides land one at a time.
    /// Re-encoded without the key when absent; the Harn field is optional,
    /// not nullable.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    author_response: Option<String>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct PriorFindingsInput {
    schema: String,
    repository: String,
    pr: u64,
    head_sha: String,
    findings: Vec<PriorReviewFinding>,
    /// What the gatherer learned about the earlier review round, if any: the
    /// head it reviewed and how each file moved since. Passed through as a
    /// value because the Harn contract owns its shape. The Harn field is
    /// optional, not nullable, so a packet that omits it is re-encoded
    /// without the key rather than with a null the contract would refuse.
    #[serde(default, skip_serializing_if = "Value::is_null")]
    previous_round: Value,
}

#[derive(Debug, PartialEq, Eq)]
struct ReviewIdentity {
    repository: String,
    pr: u64,
    head_sha: String,
}

pub(super) fn validate_review_input_args(args: &AgentArgs) -> Result<()> {
    if args.review_prior_findings.is_some()
        && args.from_diff.is_some()
        && args
            .review_head_sha
            .as_deref()
            .unwrap_or("")
            .trim()
            .is_empty()
    {
        return Err(super::usage_err(
            "agent --review-prior-findings with --from-diff requires --review-head-sha <SHA> to bind the packet to the reviewed tree.",
        ));
    }
    if let Some(head_sha) = args.review_head_sha.as_deref() {
        let valid = head_sha.len() == 40
            && head_sha.bytes().all(|byte| byte.is_ascii_hexdigit())
            && head_sha == head_sha.to_ascii_lowercase();
        if !valid {
            return Err(super::usage_err(
                "agent --review-head-sha must be an exact 40-character lowercase hexadecimal commit SHA.",
            ));
        }
    }
    Ok(())
}

/// Resolve the reviewed tree's identity from the surface that actually owns
/// it. A fetched PR carries these facts in its metadata; a diff on disk does
/// not, so its caller must bind the PR and exact event head explicitly.
fn review_identity(
    args: &AgentArgs,
    pr_context: Option<&GitHubPrContext>,
) -> Option<ReviewIdentity> {
    if args.from_diff.is_some() {
        let (Some(reference), Some(head_sha)) =
            (args.review_pr.as_deref(), args.review_head_sha.as_deref())
        else {
            return None;
        };
        let (repository, pr) = parse_review_pr(reference)?;
        return Some(ReviewIdentity {
            repository,
            pr: u64::try_from(pr).ok()?,
            head_sha: head_sha.trim().to_string(),
        });
    }
    let metadata = &pr_context?.metadata;
    Some(ReviewIdentity {
        repository: metadata.get("repository")?.as_str()?.to_string(),
        pr: metadata.get("number")?.as_u64()?,
        head_sha: metadata.get("head_sha")?.as_str()?.to_string(),
    })
}

pub(super) fn load_review_prior_findings(
    args: &AgentArgs,
    pr_context: Option<&GitHubPrContext>,
) -> Result<Option<Value>> {
    let Some(path) = args.review_prior_findings.as_deref() else {
        return Ok(None);
    };
    let raw = std::fs::read_to_string(path).map_err(|error| {
        super::usage_err(&format!(
            "could not read --review-prior-findings {path}: {error}"
        ))
    })?;
    let input: PriorFindingsInput = serde_json::from_str(&raw).map_err(|error| {
        super::usage_err(&format!("invalid --review-prior-findings {path}: {error}"))
    })?;
    let Some(identity) = review_identity(args, pr_context) else {
        return Err(super::usage_err(
            "--review-prior-findings requires an exact pull-request identity",
        ));
    };
    if input.repository != identity.repository
        || input.pr != identity.pr
        || input.head_sha != identity.head_sha
    {
        return Err(super::usage_err(
            "--review-prior-findings does not match the exact repository, pull request, and head under review",
        ));
    }
    // Serde owns only the closed transport shape and this adapter owns the
    // exact PR identity. Fingerprint, path, uniqueness, and proof semantics are
    // validated once by Harn's SchemaContract before the review can start.
    //
    // THE SCHEMA STRING IS DELIBERATELY NOT COMPARED HERE (bc#8710). It named
    // the same contract as Harn's `REVIEW_PRIOR_FINDINGS_SCHEMA`, and two
    // copies of a version string that must be equal is a skew waiting for the
    // first change that touches one of them. Reviews can run the merge base's
    // binary against the head's pipelines, which puts the two copies on
    // different commits by design, and the mismatch surfaced as this
    // function's identity error, naming the repository and pull request and
    // head while the schema version was what actually differed.
    //
    // So the version has one owner and it is the Harn contract that validates
    // the packet's meaning. What stays here is the coupling worth keeping: the
    // struct is `deny_unknown_fields`, so a field added on either side fails
    // at decode above and names the offending field, which is an error that
    // explains itself.
    Ok(Some(
        serde_json::to_value(input).expect("typed prior findings are JSON-shaped"),
    ))
}

const AGENT_DEADLINE_CLEANUP_RESERVE_MS: i64 = 5_000;

/// The one typed handoff from the headless wall-clock owner to Harn's agent
/// loop. `deadline_ms` is a duration from `agent_loop` entry, not an absolute
/// timestamp. The reserve leaves the Rust driver time to receive the terminal
/// ACP frame and shut the in-process engine down before its own wall expires.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
struct AgentDeadlineReceipt {
    schema_version: u8,
    kind: &'static str,
    source: &'static str,
    outer_timeout_ms: i64,
    cleanup_reserve_ms: i64,
    deadline_ms: i64,
}

fn agent_deadline_receipt(timeouts: AgentTurnTimeouts) -> AgentDeadlineReceipt {
    let outer_timeout_ms = timeouts.wall_clock_ms;
    AgentDeadlineReceipt {
        schema_version: 1,
        kind: "burin.agent_deadline.v1",
        source: timeouts.deadline_source.receipt_value(),
        outer_timeout_ms,
        cleanup_reserve_ms: AGENT_DEADLINE_CLEANUP_RESERVE_MS,
        deadline_ms: outer_timeout_ms
            .saturating_sub(AGENT_DEADLINE_CLEANUP_RESERVE_MS)
            .max(1),
    }
}

/// Explicit caller-pinned smart-escalation override (CLI flags / env). Only a
/// present model pins the target; provider/tool_format refine it.
#[derive(Debug, Clone, Default)]
struct SmartEscalationOverride {
    model: Option<String>,
    provider: Option<String>,
    tool_format: Option<String>,
}

/// Build the explicit smart-escalation override from CLI flags, falling back to
/// the `BURIN_SMART_*` env vars and then the eval-surface `BURIN_EVAL_SMART_*`
/// names.
///
/// Accepting BOTH env spellings is deliberate: `run-gauntlet.sh` and the pipeline
/// escalation overlay (`lib/run-eval/overlays.harn`) use `BURIN_EVAL_SMART_MODEL`
/// / `_PROVIDER`, while this headless producer historically read only
/// `BURIN_SMART_MODEL`. With the two diverged, a gauntlet run that pinned
/// `BURIN_EVAL_SMART_MODEL` silently fell through to catalog auto-resolution and
/// escalated to the WRONG target. Reading both keeps operator intent honored on
/// the surface that actually sets it.
fn smart_override_from(args: &AgentArgs) -> SmartEscalationOverride {
    fn pick(cli: &Option<String>, env_keys: &[&str]) -> Option<String> {
        cli.as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_string)
            .or_else(|| {
                env_keys.iter().find_map(|key| {
                    std::env::var(key)
                        .ok()
                        .map(|v| v.trim().to_string())
                        .filter(|v| !v.is_empty())
                })
            })
    }
    SmartEscalationOverride {
        model: pick(
            &args.smart_model,
            &["BURIN_SMART_MODEL", "BURIN_EVAL_SMART_MODEL"],
        ),
        provider: pick(
            &args.smart_provider,
            &["BURIN_SMART_PROVIDER", "BURIN_EVAL_SMART_PROVIDER"],
        ),
        tool_format: pick(
            &args.smart_tool_format,
            &["BURIN_SMART_TOOL_FORMAT", "BURIN_EVAL_SMART_TOOL_FORMAT"],
        ),
    }
}

/// Assemble the pipeline-input overlay merged onto the agent run's input.
///
/// Smart-escalation fields remain explicit-override passthroughs: Harn owns
/// whether they arm. The deadline is different: Rust already resolved the one
/// wall-clock contract used by its watchdog, and this seam serializes that same
/// typed value so the inner loop can stop cooperatively first.
/// Project `--mode` and `--receipt` into the typed input review mode reads.
///
/// `selected_mode` is the channel Harn's `mode/auto.harn` already reads; this
/// surface simply had no producer for it before review mode. The `review`
/// block carries the destination plus the pull-request identity facts the
/// `--from-pr` helper already fetched, so the pipeline stamps them into the
/// receipt instead of shelling `gh` a second time.
/// The changed-file facts the receipt reports, as the pipeline reads them.
///
/// Each entry says what the file is called, how many bytes of the diff belong
/// to it, and whether a reviewer was asked to read it. The size is here because
/// a run that spends its budget against one file should name that file rather
/// than leave it to be reconstructed from the repository afterwards.
fn changed_files_json(whole_diff: &str) -> Value {
    Value::Array(
        changed_files_from_diff(whole_diff)
            .into_iter()
            .map(|file| Value::Object(file.to_json()))
            .collect(),
    )
}

fn insert_mode_input(
    overlay: &mut Map<String, Value>,
    args: &AgentArgs,
    pr_context: Option<&GitHubPrContext>,
    review_context: Option<&Value>,
    prior_findings: Option<&Value>,
) {
    let mode = args.mode.trim();
    if mode.is_empty() || mode == "agent" {
        return;
    }
    overlay.insert("selected_mode".to_string(), Value::String(mode.to_string()));
    let Some(receipt_path) = args
        .receipt
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
    else {
        return;
    };
    let identity = review_identity(args, pr_context);
    let repository = identity
        .as_ref()
        .map(|value| value.repository.as_str())
        .unwrap_or_default();
    // Empty, not "0", when there is no pull request behind the review: a
    // working-tree review records the absence rather than a PR number nobody
    // opened. The numeric form is gone with the default packet that used it;
    // Harn builds that default now and takes the number from its own input.
    let pr_text = identity
        .as_ref()
        .map(|value| value.pr.to_string())
        .unwrap_or_default();
    let head_sha = identity
        .as_ref()
        .map(|value| value.head_sha.as_str())
        .unwrap_or_default();
    overlay.insert(
        "review".to_string(),
        json!({
            "receipt_path": receipt_path,
            "pr": pr_text,
            "repository": repository,
            "head_sha": head_sha,
            "diff": pr_context.map(|context| context.diff.as_str()).unwrap_or_default(),
            // Prompt text stays bounded. Attribution needs the complete patch,
            // including deleted lines and hunks beyond the prompt cut. Absence
            // remains null, distinct from a supplied, measured empty patch.
            "full_diff": pr_context.and_then(|context| context.whole_diff.as_deref()),
            "diff_completeness": ReviewDiffCompleteness::measured(pr_context),
            // THE DENOMINATOR, SUPPLIED RATHER THAN RE-DERIVED. The receipt
            // used to parse this out of `diff` above, which is truncated for
            // the prompt, so a large change reported the files that survived
            // the cut as though they were the whole change. The host walked
            // the entire diff to build the context; this is that same answer,
            // handed over instead of guessed at a second time.
            "changed_files": pr_context
                .and_then(|context| context.whole_diff.as_deref().map(changed_files_json))
                .unwrap_or(Value::Null),
            // Absent, not empty, when nothing was gathered. Harn's
            // `review-input-context.harn` renders no block at all for an absent
            // one, which is the difference between "this change stands alone"
            // and "nobody looked".
            "context": review_context.cloned().unwrap_or(Value::Null),
        }),
    );
    // ABSENT, NOT AN EMPTY PACKET, exactly like `context` above and for a
    // sharper reason (bc#8710). This used to hand Harn a default packet built
    // here and stamped with a schema constant kept in this file. Harn's
    // `review_context_for_input` already builds that identical default from
    // the contract's own constant when the key is absent, so the copy here
    // bought nothing and cost the version string a second owner.
    if let Some(gathered) = prior_findings {
        overlay
            .get_mut("review")
            .and_then(|review| review.as_object_mut())
            .expect("the review overlay was just inserted as an object")
            .insert("prior_findings".to_string(), gathered.clone());
    }
}

#[cfg(test)]
#[path = "pipeline_input_transport_tests.rs"]
mod transport_tests;

pub(super) fn agent_pipeline_input_overlay(
    project_root: &str,
    resolved: &ResolvedModel,
    args: &AgentArgs,
    timeouts: AgentTurnTimeouts,
    pr_context: Option<&GitHubPrContext>,
    review_context: Option<&Value>,
    prior_findings: Option<&Value>,
) -> Map<String, Value> {
    let mut overlay = Map::new();
    insert_mode_input(
        &mut overlay,
        args,
        pr_context,
        review_context,
        prior_findings,
    );
    overlay.insert(
        "agent_deadline".to_string(),
        serde_json::to_value(agent_deadline_receipt(timeouts))
            .expect("agent deadline receipt is JSON-shaped"),
    );
    if args.no_web {
        overlay.insert("web_tools_enabled".to_string(), Value::Bool(false));
    }
    // The agent and signal settings live in `~/.burin/config.json`, which the sandboxed pipeline
    // cannot read. One owner builds them for every Rust host.
    overlay.extend(
        burin_tui_util::agent_config::agent_settings_pipeline_input_overlay(
            &burin_tui_util::agent_config::load(),
        ),
    );
    overlay.extend(
        burin_tui_util::signals_config::signals_pipeline_input_overlay(
            &burin_tui_util::signals_config::load(),
        ),
    );
    if args.thinking {
        overlay.insert("selected_thinking".to_string(), Value::Bool(true));
    }
    // Preflight and the real agent turn must share one verification contract,
    // and both must read the objective the operator stated rather than
    // re-deriving one from the task text. `SessionGoalInput` owns that
    // reconciliation (flags over env) for every headless path.
    SessionGoalInput::resolve(
        args.verify_command.as_deref(),
        args.goal.as_deref(),
        args.goal_acceptance.as_deref(),
        args.needs_link,
    )
    .insert_into(&mut overlay);
    // Not an oracle: the run is told these and the completion gate runs them
    // (`pipelines/lib/runtime/verify-command.harn` `declared_required_checks`).
    // Absent when none were declared, so such a run's input is unchanged.
    let required_checks: Vec<Value> = args
        .required_checks
        .iter()
        .map(|command| command.trim())
        .filter(|command| !command.is_empty())
        .map(|command| Value::String(command.to_string()))
        .collect();
    if !required_checks.is_empty() {
        overlay.insert("required_checks".to_string(), Value::Array(required_checks));
    }
    let over = smart_override_from(args);
    if let Some(model) = over.model {
        eprintln!(
            "[burin headless] smart-escalation explicit target: primary {}:{} -> {}:{} (tool_format={}); Harn owns arming",
            resolved.provider,
            resolved.model_id,
            over.provider.as_deref().unwrap_or("<harn-resolved>"),
            model,
            over.tool_format.as_deref().unwrap_or("<catalog-default>"),
        );
        // C13: preflight an explicitly pinned target provider's key up front.
        // This validates caller input without predicting whether Harn will arm
        // the ladder.
        if let Some(provider) = &over.provider {
            if let Some(catalog) =
                burin_tui_util::model_catalog::ProviderCatalog::load_for_project(project_root)
            {
                if let Err(err) = crate::model_resolve::preflight_provider_key_with_catalog(
                    project_root,
                    &catalog,
                    provider,
                ) {
                    eprintln!(
                        "[burin headless] smart-escalation target {provider}:{model} has no usable API key ({err}); if Harn arms the ladder, dispatch would fail. Set the provider key or pin a keyed --smart-provider/--smart-model.",
                    );
                }
            }
        }
        overlay.insert("smart_model".to_string(), Value::String(model));
        if let Some(provider) = over.provider {
            overlay.insert("smart_provider".to_string(), Value::String(provider));
        }
        if let Some(fmt) = over.tool_format {
            overlay.insert("smart_tool_format".to_string(), Value::String(fmt));
        }
    }
    overlay
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Deliberately not the real contract string (bc#8710).
    ///
    /// These packets are accepted with a schema value that means nothing,
    /// which is the assertion: this host no longer interprets the version, so
    /// nothing here can drift away from the Harn constant that owns it. A
    /// fixture repeating the real string would also be the second copy the
    /// `check-prior-findings-schema-owner` guard exists to forbid.
    const UNINTERPRETED_SCHEMA: &str = "schema-string-this-host-does-not-interpret";

    use super::super::agent_turn_timeouts;
    use super::super::testing::{agent_args, resolved_cheap_primary, EnvGuard};
    use super::super::validate_agent_args;

    /// The diff the review workflow materializes, written where a real
    /// `--from-diff` build can read it.
    fn write_review_diff(root: &std::path::Path) -> std::path::PathBuf {
        let path = root.join("review.diff");
        std::fs::write(
            &path,
            "diff --git a/src/lib.rs b/src/lib.rs\n--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1 +1 @@\n-old\n+new\n",
        )
        .expect("write review diff");
        path
    }

    /// Build the context through the production owner rather than by hand, so
    /// this test fails if the local-diff metadata shape changes.
    fn build_local_diff_context(diff_path: &std::path::Path) -> GitHubPrContext {
        burin_tui_util::local_diff_context::build_agent_task(
            &burin_tui_util::local_diff_context::LocalDiffContextOptions {
                source: diff_path.display().to_string(),
                base_task: None,
                max_diff_bytes: 0,
                protected: burin_tui_util::protected_paths::ProtectedPaths::default(),
            },
        )
        .expect("the workflow's materialized diff builds a context")
    }

    fn overlay_for(args: &AgentArgs) -> Map<String, Value> {
        let resolved = resolved_cheap_primary();
        let reasoning_effort =
            super::super::reasoning_effort::ReasoningEffortRequest::resolve(args, &resolved);
        reasoning_effort.insert_into_pipeline_input(agent_pipeline_input_overlay(
            "/tmp/no-such-project",
            &resolved,
            args,
            agent_turn_timeouts(args).expect("test arguments use valid timeouts"),
            None,
            None,
            None,
        ))
    }

    /// The headless run's real overlay builder delivers resolved agent settings.
    #[test]
    fn the_headless_pipeline_input_delivers_the_agent_settings() {
        let overlay = overlay_for(&agent_args());
        assert!(overlay["terminal_wrapup_enabled"].is_boolean());
    }

    #[test]
    fn an_ungathered_review_context_is_null_rather_than_an_empty_object() {
        // The difference this test exists for: Harn renders no context block at
        // all for a null, and renders "not gathered, here is why" for an object
        // whose sections are unavailable. An empty object here would make a run
        // that never had a repository report three absences it did not cause.
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some("/tmp/review.json".to_string());
        let overlay = overlay_for(&args);
        assert_eq!(overlay["review"]["context"], Value::Null);
    }

    #[test]
    fn a_gathered_review_context_travels_verbatim() {
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some("/tmp/review.json".to_string());
        let gathered = json!({
            "author_trajectory": {"available": true, "reason": "", "entries": []},
        });
        let overlay = agent_pipeline_input_overlay(
            "/tmp/no-such-project",
            &resolved_cheap_primary(),
            &args,
            agent_turn_timeouts(&args).expect("test arguments use valid timeouts"),
            None,
            Some(&gathered),
            None,
        );
        assert_eq!(overlay["review"]["context"], gathered);
    }

    #[test]
    fn review_mode_projects_its_receipt_path_and_pr_identity() {
        // The load-bearing wiring. A review run whose receipt path never reaches
        // the pipeline calls `emit_review`, fails to write, and burns its whole
        // budget retrying — which is exactly what happened before this was
        // covered.
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some("/tmp/review.json".to_string());
        let context = GitHubPrContext {
            task: String::new(),
            metadata: json!({
                "number": 7972,
                "repository": "example-org/example-repo",
                "head_sha": "abc123",
            }),
            diff: "@@ -1,2 +1,3 @@\n+let total = 0;\n".to_string(),
            whole_diff: Some("@@ -1,2 +1,3 @@\n+let total = 0;\n".to_string()),
        };
        let overlay = agent_pipeline_input_overlay(
            "/tmp/no-such-project",
            &resolved_cheap_primary(),
            &args,
            agent_turn_timeouts(&args).expect("test arguments use valid timeouts"),
            Some(&context),
            None,
            None,
        );
        assert_eq!(overlay["selected_mode"], json!("review"));
        assert_eq!(overlay["review"]["receipt_path"], json!("/tmp/review.json"));
        assert_eq!(
            overlay["review"]["repository"],
            json!("example-org/example-repo")
        );
        assert_eq!(overlay["review"]["head_sha"], json!("abc123"));
        assert_eq!(overlay["review"]["pr"], json!("7972"));
        // The diff travels with the identity facts. Without it the pipeline
        // has to resolve a finding's line against the workspace, which is not
        // checked out at the reviewed head and may not contain the line at all.
        assert_eq!(
            overlay["review"]["diff"],
            json!("@@ -1,2 +1,3 @@\n+let total = 0;\n")
        );
    }

    #[test]
    fn materialized_diff_uses_the_callers_exact_pr_head_identity() {
        let root = tempfile::tempdir().expect("tempdir");
        let diff_path = write_review_diff(root.path());
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some("/tmp/review.json".to_string());
        args.from_diff = Some(diff_path.display().to_string());
        args.review_pr = Some("example-org/example-repo#8564".to_string());
        args.review_head_sha = Some("a".repeat(40));
        // The context the review workflow actually builds, from the real
        // `--from-diff` owner: a materialized diff carries no PR identity of
        // its own, which is exactly the case this binding exists for.
        let local_context = build_local_diff_context(&diff_path);

        let overlay = agent_pipeline_input_overlay(
            "/tmp/no-such-project",
            &resolved_cheap_primary(),
            &args,
            agent_turn_timeouts(&args).expect("test arguments use valid timeouts"),
            Some(&local_context),
            None,
            None,
        );

        assert_eq!(
            overlay["review"]["repository"],
            json!("example-org/example-repo")
        );
        assert_eq!(overlay["review"]["pr"], json!("8564"));
        assert_eq!(overlay["review"]["head_sha"], json!("a".repeat(40)));
        // ABSENT, not an empty packet (bc#8710). Rust used to synthesize a
        // default here stamped with its own copy of the schema string. Harn
        // builds that default from the contract's own constant when the key is
        // missing, so the key must actually be missing for it to fire.
        assert!(
            overlay["review"].get("prior_findings").is_none(),
            "no gathered packet must leave the key absent so Harn supplies its own default"
        );
    }

    #[test]
    fn materialized_diff_accepts_an_exactly_bound_prior_packet() {
        let root = tempfile::tempdir().expect("tempdir");
        let packet = root.path().join("prior.json");
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": "a".repeat(40),
                "findings": [],
            })
            .to_string(),
        )
        .expect("write packet");
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some(root.path().join("receipt.json").display().to_string());
        args.review_prior_findings = Some(packet.display().to_string());
        let diff_path = write_review_diff(root.path());
        args.from_diff = Some(diff_path.display().to_string());
        args.review_pr = Some("example-org/example-repo#8564".to_string());
        args.review_head_sha = Some("a".repeat(40));
        let local_context = build_local_diff_context(&diff_path);

        let loaded = load_review_prior_findings(&args, Some(&local_context))
            .expect("the event-bound identity must accept its exact packet")
            .expect("a packet path was supplied");

        assert_eq!(loaded["repository"], json!("example-org/example-repo"));
        assert_eq!(loaded["pr"], json!(8564));
        assert_eq!(loaded["head_sha"], json!("a".repeat(40)));
    }

    #[test]
    fn a_materialized_prior_packet_requires_an_exact_review_head() {
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some("/tmp/review.json".to_string());
        args.review_prior_findings = Some("/tmp/prior.json".to_string());
        args.from_diff = Some("/tmp/review.diff".to_string());
        args.review_pr = Some("example-org/example-repo#8564".to_string());

        assert!(validate_review_input_args(&args)
            .expect_err("an unbound packet must fail before a paid turn")
            .to_string()
            .contains("--review-head-sha"));
        args.review_head_sha = Some("a".repeat(40));
        validate_review_input_args(&args).expect("an exact event head binds the packet");
    }

    #[test]
    fn a_fetched_pull_request_binds_its_packet_to_the_fetched_head() {
        // The other real context builder: `--from-pr` fetches its identity, so
        // the packet is checked against the head `gh` actually reported.
        let _guard = EnvGuard::new(&["BURIN_GH_BINARY"]);
        let root = tempfile::tempdir().expect("tempdir");
        let head = "b".repeat(40);
        let gh = root.path().join("gh");
        burin_tui_util::test_exec::publish_shell_stub(
            &gh,
            &format!(
                r#"if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  cat <<'JSON'
{{"number":8564,"title":"t","url":"https://github.com/example-org/example-repo/pull/8564","headRefName":"lane","baseRefName":"main","headRefOid":"{head}","body":"b","author":{{"login":"octo"}}}}
JSON
  exit 0
fi
if [ "$1" = "api" ] && [ "$2" = "repos/example-org/example-repo/pulls/8564" ]; then
  printf '%s\n' 'dddddddddddddddddddddddddddddddddddddddd'
  exit 0
fi
printf '%s\n' 'diff --git a/src/lib.rs b/src/lib.rs'
exit 0
"#
            ),
        );
        std::env::set_var("BURIN_GH_BINARY", &gh);
        let context = burin_tui_util::github_pr_context::build_agent_task(
            root.path().to_str().expect("utf-8 tempdir"),
            &burin_tui_util::github_pr_context::GitHubPrContextOptions {
                reference: "example-org/example-repo#8564".to_string(),
                base_task: None,
                trigger_comment: None,
                max_diff_bytes: 0,
                protected: burin_tui_util::protected_paths::ProtectedPaths::default(),
            },
        )
        .expect("a fetched pull request builds a context");

        let packet = root.path().join("prior.json");
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": head,
                "findings": [],
            })
            .to_string(),
        )
        .expect("write packet");
        let mut args = agent_args();
        args.mode = "review".to_string();
        args.receipt = Some(root.path().join("receipt.json").display().to_string());
        args.review_prior_findings = Some(packet.display().to_string());
        args.from_pr = Some("example-org/example-repo#8564".to_string());

        let loaded = load_review_prior_findings(&args, Some(&context))
            .expect("the fetched head accepts its exact packet")
            .expect("a packet path was supplied");
        assert_eq!(loaded["head_sha"], json!(head));

        // A populated packet, shaped exactly as the gatherer writes it. The
        // transport struct denies unknown fields, so the command a later head
        // has to re-run reaches the pipeline only if this decoder names it.
        let recorded = "pnpm run review:calibrate -- --case injected-missing-registry-row";
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": head,
                "findings": [{
                    "fingerprint": "af648359df8ea848",
                    "thread_ids": ["PRRT_kwDO"],
                    "file": "scripts/review-calibrate.ts",
                    "body": "blocking: the documented invocation passes a doubled separator.",
                    "evidence_command": recorded,
                    "original_heads": ["b".repeat(40)],
                }],
            })
            .to_string(),
        )
        .expect("rewrite packet");
        let populated = load_review_prior_findings(&args, Some(&context))
            .expect("a populated packet at the exact head is accepted")
            .expect("a packet path was supplied");
        assert_eq!(
            populated["findings"][0]["evidence_command"],
            json!(recorded)
        );
        // A gatherer that predates the author's reply omits it; the packet
        // still decodes and reaches the pipeline without the key, which is
        // what the Harn contract's optional field admits (a null would not be).
        assert!(populated["findings"][0].get("author_response").is_none());

        // The reply, when the gatherer carries it, reaches the pipeline verbatim.
        let answered = "Fixed in b0e37e4c: the separator is now passed once.";
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": head,
                "findings": [{
                    "fingerprint": "af648359df8ea848",
                    "thread_ids": ["PRRT_kwDO"],
                    "file": "scripts/review-calibrate.ts",
                    "body": "blocking: the documented invocation passes a doubled separator.",
                    "evidence_command": recorded,
                    "original_heads": ["b".repeat(40)],
                    "author_response": answered,
                }],
            })
            .to_string(),
        )
        .expect("rewrite packet with a reply");
        let with_reply = load_review_prior_findings(&args, Some(&context))
            .expect("a packet carrying the author's reply is accepted")
            .expect("a packet path was supplied");
        assert_eq!(
            with_reply["findings"][0]["author_response"],
            json!(answered)
        );
        // The packet from a gatherer that predates the round delta carries no
        // `previous_round`; it decodes and reaches the pipeline without the key.
        assert!(with_reply.get("previous_round").is_none());

        // A round delta, when the gatherer carries it, passes through untouched:
        // its shape is the Harn contract's to judge, not this adapter's.
        let round = json!({
            "status": "computed",
            "head_sha": "b".repeat(40),
            "base_sha": "c".repeat(40),
            "summary": "LGTM with one nit.",
            "reason": "",
            "files": [{"path": "scripts/review-calibrate.ts", "change": "changed", "base_moved": false}],
        });
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": head,
                "findings": [],
                "previous_round": round,
            })
            .to_string(),
        )
        .expect("rewrite packet with a round delta");
        let with_round = load_review_prior_findings(&args, Some(&context))
            .expect("a packet carrying the round delta is accepted")
            .expect("a packet path was supplied");
        assert_eq!(with_round["previous_round"], round);

        // A packet bound to any other head is refused before a paid turn.
        std::fs::write(
            &packet,
            json!({
                "schema": UNINTERPRETED_SCHEMA,
                "repository": "example-org/example-repo",
                "pr": 8564,
                "head_sha": "c".repeat(40),
                "findings": [],
            })
            .to_string(),
        )
        .expect("rewrite packet");
        assert!(load_review_prior_findings(&args, Some(&context))
            .expect_err("a packet for another head must be refused")
            .to_string()
            .contains("does not match the exact repository"));
    }

    #[test]
    fn an_ordinary_agent_run_projects_no_mode_or_review_keys() {
        // The negative control: review wiring must not leak into every run.
        let overlay = overlay_for(&agent_args());
        assert!(overlay.get("selected_mode").is_none());
        assert!(overlay.get("review").is_none());
    }

    fn explicit_timeouts(seconds: u64) -> AgentTurnTimeouts {
        let mut args = agent_args();
        args.timeout = Some(seconds);
        agent_turn_timeouts(&args).expect("test timeout is valid")
    }

    #[test]
    fn no_web_is_a_supported_agent_flag() {
        let _guard = EnvGuard::new(&[
            "BURIN_SMART_ESCALATION",
            "BURIN_SMART_MODEL",
            "BURIN_SMART_PROVIDER",
            "BURIN_SMART_TOOL_FORMAT",
            "BURIN_EVAL_SMART_MODEL",
            "BURIN_EVAL_SMART_PROVIDER",
            "BURIN_EVAL_SMART_TOOL_FORMAT",
            "BURIN_FLAGS_LOCAL_FILE",
            "BURIN_FLAGS_FILE",
        ]);
        let mut args = agent_args();
        args.no_web = true;
        validate_agent_args(&args).expect("no-web should be accepted");
        let overlay = overlay_for(&args);
        assert_eq!(overlay["web_tools_enabled"], serde_json::json!(false));
        // No explicit target override: no smart_* keys leak into the overlay.
        assert!(!overlay.contains_key("smart_model"));
    }

    #[test]
    fn reasoning_controls_project_to_the_canonical_pipeline_input() {
        let mut args = agent_args();
        args.thinking = true;
        args.effort = Some(crate::cli::ReasoningEffort::Xhigh);

        validate_agent_args(&args).expect("model controls should be accepted");
        let overlay = overlay_for(&args);

        assert_eq!(overlay["selected_thinking"], serde_json::json!(true));
        assert_eq!(
            overlay["selected_reasoning_effort"],
            serde_json::json!("xhigh")
        );
    }

    #[test]
    fn automatic_model_controls_inject_nothing() {
        let args = agent_args();
        let overlay = overlay_for(&args);

        assert!(!overlay.contains_key("selected_thinking"));
        assert!(!overlay.contains_key("selected_reasoning_effort"));
    }

    /// `--required-check` reaches the key the completion gate reads, from argv,
    /// so a renamed flag or key cannot leave the gate with nothing to run.
    #[test]
    fn required_checks_reach_the_agent_pipeline_and_are_absent_otherwise() {
        use clap::Parser;
        let parse = |argv: &[&str]| {
            let cli = crate::cli::Cli::try_parse_from(argv).expect("parse");
            let crate::cli::Command::Agent(args) = cli.command else {
                panic!("expected agent")
            };
            args
        };
        let args = parse(&[
            "burin headless",
            "agent",
            "--required-check",
            "python3 -m unittest",
            "--required-check",
            "  ",
            "--required-check",
            "ruff check .",
            "fix it",
        ]);
        assert_eq!(
            overlay_for(&args)["required_checks"],
            serde_json::json!(["python3 -m unittest", "ruff check ."])
        );
        assert!(!overlay_for(&parse(&["burin headless", "agent", "fix it"]))
            .contains_key("required_checks"));
    }

    #[test]
    fn explicit_verify_command_reaches_the_agent_pipeline() {
        let _guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);
        std::env::set_var("BURIN_VERIFY_COMMAND", "make test");

        let args = agent_args();
        let overlay = overlay_for(&args);

        assert_eq!(overlay["verify_command"], serde_json::json!("make test"));
    }

    /// The declaration reaches the preflight through the real path.
    ///
    /// The falsifier this pins is a reachability one, and it is the reason the
    /// test exists: the explicit declaration was a builder no production
    /// caller invoked, so its unit tests passed while no run could ever take
    /// that branch. An unreachable "contract wins" rule is a rule that always
    /// loses (#9079).
    #[test]
    fn a_declared_link_requirement_reaches_the_agent_pipeline() {
        let guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);
        guard.remove("BURIN_VERIFY_COMMAND");

        let mut args = agent_args();
        // A verifier whose shape derives NOT-linking, so a pass here cannot
        // come from the derivation agreeing by accident.
        args.verify_command = Some("cargo fmt --check".to_string());
        args.needs_link = Some(true);

        let overlay = overlay_for(&args);

        assert_eq!(
            overlay[crate::session_goal_input::NEEDS_LINK_KEY],
            serde_json::json!(true),
            "an explicit declaration must win over the verifier's shape"
        );
        assert_eq!(
            overlay[crate::session_goal_input::NEEDS_LINK_REASON_KEY],
            serde_json::json!("required")
        );
    }

    /// The negative control for the case above: with no declaration the same
    /// verifier derives its own answer, so the assertion above is measuring
    /// the flag rather than the default.
    #[test]
    fn an_undeclared_link_requirement_derives_from_the_verifier() {
        let guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);
        guard.remove("BURIN_VERIFY_COMMAND");

        let mut args = agent_args();
        args.verify_command = Some("cargo fmt --check".to_string());
        args.needs_link = None;

        let overlay = overlay_for(&args);

        assert_eq!(
            overlay[crate::session_goal_input::NEEDS_LINK_KEY],
            serde_json::json!(false)
        );
        assert_eq!(
            overlay[crate::session_goal_input::NEEDS_LINK_REASON_KEY],
            serde_json::json!("derived_non_linking")
        );
    }

    #[test]
    fn verify_command_flag_supersedes_the_legacy_env_var() {
        // The falsifier this pins: if the env read still won, a caller that
        // passed `--verify-command` inside an eval lane (which exports
        // BURIN_VERIFY_COMMAND for the whole process) would silently run the
        // lane's verifier instead of the one they named.
        let _guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);
        std::env::set_var("BURIN_VERIFY_COMMAND", "make test");

        let mut args = agent_args();
        args.verify_command = Some("  cargo test -p burin  ".to_string());
        validate_agent_args(&args).expect("an explicit verifier should be accepted");

        let overlay = overlay_for(&args);

        assert_eq!(
            overlay["verify_command"],
            serde_json::json!("cargo test -p burin")
        );
    }

    #[test]
    fn explicit_goal_reaches_the_agent_pipeline_as_typed_input() {
        let _guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);

        let mut args = agent_args();
        args.goal = Some("Ship the budget-typed session goal slice".to_string());
        args.goal_acceptance = Some("headless surface census stays green".to_string());
        validate_agent_args(&args).expect("an explicit goal should be accepted");

        let overlay = overlay_for(&args);

        assert_eq!(
            overlay["session_goal_objective"],
            serde_json::json!("Ship the budget-typed session goal slice"),
            "the objective must reach Harn as typed input, not as task prose"
        );
        assert_eq!(
            overlay["session_goal_acceptance"],
            serde_json::json!("headless surface census stays green")
        );
        assert!(
            !overlay.contains_key("verify_command"),
            "declaring a goal must not fabricate a verifier"
        );
    }

    #[test]
    fn an_undeclared_goal_injects_no_goal_keys() {
        // An empty `session_goal_objective` would read to Harn as an explicit
        // declaration and overwrite the task-derived objective with nothing.
        let _guard = EnvGuard::new(&["BURIN_VERIFY_COMMAND"]);

        let args = agent_args();
        let overlay = overlay_for(&args);

        assert!(!overlay.contains_key("session_goal_objective"));
        assert!(!overlay.contains_key("session_goal_acceptance"));
        assert!(!overlay.contains_key("verify_command"));
    }

    #[test]
    fn explicit_wall_clock_projects_typed_agent_deadline_with_cleanup_reserve() {
        let mut args = agent_args();
        args.timeout = Some(600);

        let overlay = overlay_for(&args);

        assert_eq!(
            overlay["agent_deadline"],
            serde_json::json!({
                "schema_version": 1,
                "kind": "burin.agent_deadline.v1",
                "source": "headless_explicit_timeout",
                "outer_timeout_ms": 600_000,
                "cleanup_reserve_ms": 5_000,
                "deadline_ms": 595_000,
            })
        );
    }

    #[test]
    fn deadline_projection_saturates_below_cleanup_reserve() {
        assert_eq!(agent_deadline_receipt(explicit_timeouts(5)).deadline_ms, 1);
        assert_eq!(
            agent_deadline_receipt(explicit_timeouts(super::super::MAX_HARN_TIMEOUT_SECS))
                .outer_timeout_ms,
            (super::super::MAX_HARN_TIMEOUT_SECS * 1_000) as i64,
            "the largest accepted timeout must stay an integer on Harn's wire"
        );
    }

    #[test]
    fn default_headless_agent_projects_its_resolved_wall_clock() {
        let args = agent_args();
        let overlay = overlay_for(&args);

        assert_eq!(
            overlay["agent_deadline"],
            serde_json::json!({
                "schema_version": 1,
                "kind": "burin.agent_deadline.v1",
                "source": "headless_default_timeout",
                "outer_timeout_ms": 1_800_000,
                "cleanup_reserve_ms": 5_000,
                "deadline_ms": 1_795_000,
            })
        );
    }

    #[test]
    fn smart_escalation_overlay_passes_override_without_host_side_arming() {
        let _guard = EnvGuard::new(&[
            "BURIN_SMART_ESCALATION",
            "BURIN_SMART_MODEL",
            "BURIN_SMART_PROVIDER",
            "BURIN_SMART_TOOL_FORMAT",
            "BURIN_EVAL_SMART_MODEL",
            "BURIN_EVAL_SMART_PROVIDER",
            "BURIN_EVAL_SMART_TOOL_FORMAT",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PIPELINE_DIR",
            "HARN_PIPELINE",
            "BURIN_FLAGS_LOCAL_FILE",
            "BURIN_FLAGS_FILE",
        ]);
        // Pin a target without setting any arming input. The host passes
        // configuration through; Harn alone decides whether to use it.
        std::env::set_var("BURIN_SMART_MODEL", "or-sonnet46");
        std::env::set_var("BURIN_SMART_TOOL_FORMAT", "native");

        let args = agent_args();
        let overlay = overlay_for(&args);

        // Explicit fields pass through VERBATIM — including alias selectors,
        // whose catalog resolution (provider backfill etc.) is now Harn-owned
        // (lib/runtime/smart-escalation.harn).
        assert_eq!(
            overlay.get("smart_model"),
            Some(&serde_json::json!("or-sonnet46")),
            "overlay must carry the explicit smart-escalation model verbatim"
        );
        assert!(
            !overlay.contains_key("smart_provider"),
            "no explicit provider was pinned; Harn resolves it from the catalog"
        );
        assert_eq!(
            overlay.get("smart_tool_format"),
            Some(&serde_json::json!("native")),
            "an explicitly pinned tool_format passes through"
        );
    }

    #[test]
    fn smart_escalation_overlay_injects_nothing_without_explicit_override() {
        // The ladder is ACTIVE but no target is pinned: the overlay must stay
        // empty so the Harn pipeline derives the target itself. Injecting a
        // host-ranked pick here would fork the routing policy again.
        let _guard = EnvGuard::new(&[
            "BURIN_SMART_ESCALATION",
            "BURIN_SMART_MODEL",
            "BURIN_SMART_PROVIDER",
            "BURIN_SMART_TOOL_FORMAT",
            "BURIN_EVAL_SMART_MODEL",
            "BURIN_EVAL_SMART_PROVIDER",
            "BURIN_EVAL_SMART_TOOL_FORMAT",
            "BURIN_FLAGS_LOCAL_FILE",
            "BURIN_FLAGS_FILE",
        ]);
        std::env::set_var("BURIN_SMART_ESCALATION", "1");

        let args = agent_args();
        let overlay = overlay_for(&args);

        assert!(
            !overlay.contains_key("smart_model")
                && !overlay.contains_key("smart_provider")
                && !overlay.contains_key("smart_tool_format"),
            "no explicit override -> inject nothing; Harn derives in-pipeline"
        );
    }

    #[test]
    fn smart_escalation_overlay_honors_eval_surface_env_alias() {
        // run-gauntlet.sh + the pipeline escalation overlay export
        // BURIN_EVAL_SMART_MODEL / _PROVIDER (NOT BURIN_SMART_MODEL). The headless
        // producer must honor that spelling, else a gauntlet escalation run
        // silently auto-resolves to the wrong target.
        let _guard = EnvGuard::new(&[
            "BURIN_SMART_ESCALATION",
            "BURIN_SMART_MODEL",
            "BURIN_SMART_PROVIDER",
            "BURIN_SMART_TOOL_FORMAT",
            "BURIN_EVAL_SMART_MODEL",
            "BURIN_EVAL_SMART_PROVIDER",
            "BURIN_EVAL_SMART_TOOL_FORMAT",
            "BURIN_FLAGS_LOCAL_FILE",
            "BURIN_FLAGS_FILE",
        ]);
        // ONLY the eval-surface alias is set — the Rust-native var stays unset.
        std::env::set_var("BURIN_EVAL_SMART_MODEL", "claude-sonnet-4-7");
        std::env::set_var("BURIN_EVAL_SMART_PROVIDER", "anthropic");

        let args = agent_args();
        let overlay = overlay_for(&args);

        assert_eq!(
            overlay.get("smart_model"),
            Some(&serde_json::json!("claude-sonnet-4-7")),
            "BURIN_EVAL_SMART_MODEL must pin the escalation target on the headless surface"
        );
        assert_eq!(
            overlay.get("smart_provider"),
            Some(&serde_json::json!("anthropic")),
            "an explicitly pinned provider passes through"
        );
    }
}
