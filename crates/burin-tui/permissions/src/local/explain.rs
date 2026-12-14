//! `permissions explain`: the one local-policy command that answers a
//! question instead of editing a document, and the one whose answer has to say
//! how much of the live decision it reproduces (bc#6540, bc#7555).

use anyhow::Result;
use serde_json::{json, Map, Value};
use std::path::PathBuf;

use crate::permission_policy as policy;
use crate::permission_policy::{
    is_side_effect_level, ApprovalMode, Evaluation, PolicyRequest, Rule, TrustLevel,
    WorkspaceBoundary, SIDE_EFFECT_LEVELS, UNDECLARED_SIDE_EFFECT_LEVEL,
};

use super::{evaluation_json, rule_json, value_after, PermissionEvaluator};

pub(super) fn permissions_explain(
    project_root: &str,
    args: &[String],
    mode: ApprovalMode,
    evaluator: PermissionEvaluator,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    reject_unknown_side_effect(args)?;
    let request = request_from_args(project_root, args);
    let doc = policy::build_effective_policy(project_root, mode, explicit_trust);
    let evaluation = evaluator(&doc, &request);
    let decision = evaluation_json(&evaluation);
    let unevaluated = unevaluated_side_effect_rules(&doc, &request);
    Ok(json!({
        "approval_mode": mode.as_str(),
        "workspace_trust": workspace_trust_json(project_root, explicit_trust),
        "request": request_json(&request),
        "decision": decision,
        "unevaluated_rules": Value::Array(unevaluated.iter().map(|rule| rule_json(rule)).collect()),
        "gates": gates_json(),
        "summary": explain_summary(&evaluation, &unevaluated)
            .into_iter()
            .chain(external_path_grant_line(&evaluation))
            .collect::<Vec<_>>(),
    }))
}

/// Harn's source name for the workspace boundary refusing a path outside every
/// admitted root (`harn_vm::...::path_guards::SOURCE_DEFAULT_EXTERNAL_PATH`).
/// This crate has no Harn dependency; the engine's explain tests run the real
/// evaluator and fail if the spelling drifts.
const HARN_EXTERNAL_PATH_SOURCE: &str = "default_external_path";

/// How to grant the read the boundary just refused.
///
/// Harn's denial says "no external root allows it" and cannot name a Burin
/// command, so this is where a person or agent learns the surface that
/// declares one (bc#9380).
fn external_path_grant_line(evaluation: &Evaluation) -> Option<String> {
    let refused_by_boundary = evaluation.action == policy::Action::Deny
        && evaluation.receipt["matched_rule"]["source"].as_str() == Some(HARN_EXTERNAL_PATH_SOURCE);
    refused_by_boundary.then(|| {
        format!(
            "To let the agent read a directory outside the workspace without writing it, run \
             `{} <dir>`.",
            policy::ADD_READ_ROOT_COMMAND
        )
    })
}

/// Refuse a `--side-effect` Harn's ladder does not declare.
///
/// The level goes into the request context verbatim, and a level rule matches
/// by exact value, so an unrecognized one produces a request that no rule about
/// side effects can reach. The evaluator then answers from whatever is left,
/// which for a write probe on an untrusted workspace is `allow`. That is not a
/// wrong answer to the question asked; it is a right answer to a question the
/// caller did not mean to ask, and it is indistinguishable from a clean gate.
/// Refusing here is the only place the mistake is still visible.
fn reject_unknown_side_effect(args: &[String]) -> Result<()> {
    let Some(level) = value_after(args, "--side-effect") else {
        return Ok(());
    };
    if is_side_effect_level(&level) {
        return Ok(());
    }
    Err(anyhow::anyhow!(
        "[usage] `{level}` is not a side-effect level. Harn declares {}. An unrecognized level          matches no rule, so the answer would read `allow` whatever the policy says.",
        SIDE_EFFECT_LEVELS.join(", "),
    ))
}

/// The trust posture this answer was evaluated under, named in the payload.
///
/// A caller that has to tell an allow from a refusal also has to know which
/// policy document produced it. `acknowledged` says whether the invocation
/// carried an explicit acknowledgement (`--trust-workspace`); `effective` is
/// the posture that actually reached [`policy::build_effective_policy`], after
/// the ledger and the provisioned-workspace default. Reporting both is what
/// lets a reader see that the two arms of a paired probe differed because the
/// posture differed, rather than guessing from the matched rule id.
fn workspace_trust_json(project_root: &str, explicit_trust: Option<TrustLevel>) -> Value {
    let denies_mutations = policy::workspace_trust_denies_mutations(project_root, explicit_trust);
    json!({
        "acknowledged": explicit_trust == Some(TrustLevel::Trusted),
        "effective": if denies_mutations { "untrusted" } else { "trusted" },
        "source": if explicit_trust.is_some() { "invocation" } else { "ledger" },
    })
}

/// One gate a live tool call passes through, and whether `permissions explain`
/// reproduces it.
///
/// `explain` evaluates exactly one thing: Harn's approval policy over the
/// request it assembled from flags. A live call is also screened by the run
/// tool's command-text guards and by the OS sandbox, none of which can be
/// consulted outside a run. An `allow` that stays silent about that reads as a
/// prediction — a green instrument on a red path, and the shape of the loss in
/// bc#7555. So every answer carries this inventory, and an `allow` summary
/// says it out loud.
///
/// The gate names are the ones the live denial receipts carry
/// (`burin.tool_policy_denial.v1.gate` and Harn's `DenialGate`), so a user can
/// match this list against what a refused run actually reported. The
/// `gate_inventory_names_every_run_tool_denial_gate` test holds the list to the
/// pipeline that emits them.
struct GateCoverage {
    gate: &'static str,
    evaluated: bool,
    note: &'static str,
}

const GATE_COVERAGE: &[GateCoverage] = &[
    GateCoverage {
        gate: "approval_policy",
        evaluated: true,
        note: "policy rules, the sensitive-path default, and the workspace boundary for --path; \
               the run tool's consent check over command text is not part of this",
    },
    GateCoverage {
        gate: "command_policy",
        evaluated: false,
        note: "deny patterns over shell command text, applied by the run tool at call time",
    },
    GateCoverage {
        gate: "published_history",
        evaluated: false,
        note: "refuses an amend or rebase of a commit already on its upstream, \
               applied by the run tool at call time against the repository's state",
    },
    GateCoverage {
        gate: "destructive_command",
        evaluated: false,
        note: "workspace-wiping command scan, applied by the run tool at call time",
    },
    GateCoverage {
        gate: "credential_exfil",
        evaluated: false,
        note:
            "credential-exfiltration scan over command text, applied by the run tool at call time",
    },
    GateCoverage {
        gate: "egress_policy",
        evaluated: false,
        note: "network-egress scan over command text, applied by the run tool at call time",
    },
    GateCoverage {
        gate: "sandbox",
        evaluated: false,
        note: "OS read/write roots resolved per run from the session's granted roots",
    },
];

fn gates_json() -> Value {
    Value::Array(
        GATE_COVERAGE
            .iter()
            .map(|gate| {
                json!({
                    "gate": gate.gate,
                    "evaluated": gate.evaluated,
                    "note": gate.note,
                })
            })
            .collect(),
    )
}

fn gate_names(evaluated: bool) -> Vec<&'static str> {
    GATE_COVERAGE
        .iter()
        .filter(|gate| gate.evaluated == evaluated)
        .map(|gate| gate.gate)
        .collect()
}

/// The closing line of an `allow` summary: what was checked, what a live call
/// is additionally screened by, and that the decision above does not speak for
/// the latter.
///
/// Only `allow` gets it. Gates are conjunctive, so a `deny` or `ask` here is
/// at least as strict live; `allow` is the one answer another gate can
/// overturn, and the one this line exists to keep from reading as a
/// prediction. The JSON `gates` field is present on every answer.
fn gate_coverage_line(evaluation: &Evaluation) -> Option<String> {
    (evaluation.action == policy::Action::Allow).then(|| {
        format!(
            "Checked here: {}. A live call is also screened by {}, which this command \
             cannot run, so the decision above does not speak for them.",
            gate_names(true).join(", "),
            gate_names(false).join(", "),
        )
    })
}

/// The effective-policy rules `permissions explain` could not evaluate, because
/// the request it was handed carries no side effect.
///
/// At runtime the side effect comes from the tool's declared annotation, which
/// this leaf crate cannot read. `explain` assembles its request from flags, so
/// unless the user passed `--side-effect` the field is absent and a rule that
/// matches on a real level cannot match — including the built-in
/// `workspace-untrusted-read-only` deny, which is how every workspace-trust
/// question is decided. Naming the skipped rules is the honest answer: a
/// diagnostic that cannot see part of the policy has to report the blind spot
/// rather than a confident decision (bc#6540).
///
/// A rule matching [`UNDECLARED_SIDE_EFFECT_LEVEL`] is NOT skipped. The
/// evaluator normalizes an absent level to that explicit value, so such a rule
/// is evaluated and can be the rule that decides. Listing it as unevaluated
/// while it supplies the decision printed one line above is not a blind spot,
/// it is the diagnostic contradicting itself.
fn unevaluated_side_effect_rules<'a>(
    doc: &'a policy::PolicyDocument,
    request: &PolicyRequest,
) -> Vec<&'a Rule> {
    if request_side_effect(request).is_some() {
        return Vec::new();
    }
    doc.rules
        .iter()
        .filter(|rule| {
            let patterns = rule.r#match.side_effect_patterns();
            !patterns.is_empty()
                && !patterns
                    .iter()
                    .any(|pattern| pattern == UNDECLARED_SIDE_EFFECT_LEVEL)
        })
        .collect()
}

fn request_side_effect(request: &PolicyRequest) -> Option<&Value> {
    request
        .policy_decision
        .as_ref()?
        .get("context")?
        .as_object()?
        .get("side_effect")
        .filter(|value| !value.is_null())
}

/// The `summary` line channel every other local-policy command already renders
/// through. The first line keeps the decision wording unchanged when nothing was
/// skipped; when rules were skipped it says so and names them.
fn explain_summary(evaluation: &Evaluation, unevaluated: &[&Rule]) -> Vec<String> {
    let action = evaluation.action.as_str();
    let reason = if evaluation.reason.trim().is_empty() {
        "No reason supplied."
    } else {
        evaluation.reason.as_str()
    };
    if unevaluated.is_empty() {
        return std::iter::once(format!("Permission decision: {action} - {reason}"))
            .chain(gate_coverage_line(evaluation))
            .collect();
    }
    let mut levels: Vec<&str> = unevaluated
        .iter()
        .flat_map(|rule| rule.r#match.side_effect_patterns())
        .map(String::as_str)
        .collect();
    levels.sort_unstable();
    levels.dedup();
    let count = unevaluated.len();
    let skipped = if count == 1 {
        "1 rule that matches on one was not evaluated".to_string()
    } else {
        format!("{count} rules that match on one were not evaluated")
    };
    let mut lines = vec![
        format!("Permission decision (incomplete): {action} - {reason}"),
        format!("This request carries no side effect, so {skipped}:"),
    ];
    lines.extend(unevaluated.iter().map(|rule| {
        let reason = rule
            .reason
            .as_ref()
            .map(|reason| format!(" — {reason}"))
            .unwrap_or_default();
        format!(
            "  {}  {:<5} {}{reason}",
            rule.id,
            rule.action.as_str(),
            rule.r#match.format()
        )
    }));
    lines.push(format!(
        "A real tool call carries its declared side effect, so the answer above can differ \
         from what runs. Re-run with --side-effect <{}> to include these rules.",
        levels.join("|")
    ));
    lines.extend(gate_coverage_line(evaluation));
    lines
}
fn request_from_args(project_root: &str, args: &[String]) -> PolicyRequest {
    let tool_name = value_after(args, "--tool").unwrap_or_else(|| "run".to_string());
    let path = value_after(args, "--path");
    let command = value_after(args, "--command");
    let url = value_after(args, "--url");
    let tool_kind = value_after(args, "--tool-kind");
    let side_effect = value_after(args, "--side-effect");

    let mut request_args = Map::new();
    let mut context = Map::new();
    context.insert("tool_name".to_string(), json!(tool_name));
    // `--path` is, by the flag's own meaning, a path: say so, together with
    // where the workspace is, so the evaluator can run the boundary guard a
    // live call gets from its tool annotations (bc#7555).
    let workspace_boundary = Some(WorkspaceBoundary {
        root: PathBuf::from(project_root),
        declared_paths: path.iter().cloned().collect(),
    });
    if let Some(path) = path {
        request_args.insert("path".to_string(), json!(path));
    }
    if let Some(command) = command {
        request_args.insert("command".to_string(), json!(command.clone()));
        context.insert("command".to_string(), json!(command));
    }
    if let Some(url) = url {
        request_args.insert("url".to_string(), json!(url.clone()));
        context.insert("url".to_string(), json!(url));
    }
    // A live call carries the kind and level its tool declares, so explain does
    // too unless the flags override them. Without them a read under a
    // read-only external root explained as "deny" while the call ran (bc#9380).
    let declared = policy::declared_tool_side_effect(&tool_name);
    let tool_kind = tool_kind.or_else(|| {
        declared
            .map(|(kind, _)| kind.to_string())
            .filter(|kind| !kind.is_empty())
    });
    let side_effect = side_effect.or_else(|| {
        declared
            .map(|(_, level)| level.to_string())
            .filter(|level| !level.is_empty())
    });
    if let Some(tool_kind) = tool_kind {
        context.insert("tool_kind".to_string(), json!(tool_kind));
    }
    if let Some(side_effect) = side_effect {
        context.insert("side_effect".to_string(), json!(side_effect));
    }
    let mut policy_decision = Map::new();
    policy_decision.insert("context".to_string(), Value::Object(context));
    PolicyRequest {
        tool_name,
        args: request_args,
        policy_decision: Some(policy_decision),
        approval_request: None,
        workspace_boundary,
    }
}
fn request_json(request: &PolicyRequest) -> Value {
    json!({
        "toolName": request.tool_name,
        "args": Value::Object(request.args.clone()),
        "policyDecision": request
            .policy_decision
            .clone()
            .map(Value::Object)
            .unwrap_or(Value::Null),
        "workspaceBoundary": request.workspace_boundary.as_ref().map(|boundary| {
            json!({
                "root": boundary.root.to_string_lossy(),
                "declaredPaths": boundary.declared_paths,
            })
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::super::run_permissions;
    use super::super::tests::{action, temp_project, trusted_env, untrusted_env};
    use super::*;

    fn summary_text(value: &Value) -> String {
        value["summary"]
            .as_array()
            .expect("summary")
            .iter()
            .map(|line| line.as_str().expect("summary line"))
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// bc#6540: `explain` builds its request from flags, so for a tool Burin
    /// does not declare (an MCP tool) and no `--side-effect`, the
    /// untrusted-workspace deny cannot match. The reported
    /// defect was that it answered anyway, with nothing saying a whole class of
    /// rules had been skipped.
    #[test]
    fn explain_names_the_side_effect_rules_it_could_not_evaluate() {
        let project = temp_project("explain-blind");
        let _env = untrusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let explained = run_permissions(
            &root,
            &action("explain", &["--tool", "notes_write", "--path", "a.txt"]),
        )
        .expect("explain");

        let skipped: Vec<&str> = explained["unevaluated_rules"]
            .as_array()
            .expect("unevaluated_rules")
            .iter()
            .map(|rule| rule["id"].as_str().expect("rule id"))
            .collect();
        // The interactive default's own side-effect rules are skipped for the
        // same reason as the trust deny: they match on a level this request
        // does not supply. `mode-auto-edit-undeclared-side-effect` is NOT here,
        // because it matches the level the evaluator does assume.
        assert_eq!(
            skipped,
            vec![
                "workspace-untrusted-read-only",
                "mode-auto-edit-workspace-edits",
                "mode-auto-edit-side-effects",
            ]
        );

        let summary = summary_text(&explained);
        assert!(
            summary.contains("workspace-untrusted-read-only"),
            "summary must name the skipped rule: {summary}"
        );
        assert!(
            summary.contains("not evaluated"),
            "summary must report the blind spot: {summary}"
        );
        assert!(
            summary.contains("--side-effect"),
            "summary must say how to get a complete answer: {summary}"
        );

        let _ = std::fs::remove_dir_all(&project);
    }

    /// The other direction: supplying the side effect removes the blind spot, so
    /// the warning cannot be satisfied by emitting it unconditionally.
    #[test]
    fn explain_with_a_side_effect_reports_no_blind_spot() {
        let project = temp_project("explain-supplied");
        let _env = untrusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let explained = run_permissions(
            &root,
            &action(
                "explain",
                &[
                    "--tool",
                    "edit",
                    "--path",
                    "a.txt",
                    "--side-effect",
                    "workspace_write",
                ],
            ),
        )
        .expect("explain");

        assert_eq!(explained["unevaluated_rules"], json!([]));
        let summary = summary_text(&explained);
        assert!(
            !summary.contains("not evaluated"),
            "a request carrying a side effect has no blind spot: {summary}"
        );
        assert!(
            summary.starts_with("Permission decision: "),
            "the decision line stays unqualified: {summary}"
        );

        let _ = std::fs::remove_dir_all(&project);
    }

    /// And a policy holding no side-effect rules at all warns about nothing.
    ///
    /// `--approval-mode auto` is what makes that premise true: it is the one
    /// tier that contributes no rules, so a trusted workspace leaves the
    /// document empty. Without it this would silently stop testing its own
    /// claim, because the interactive default's rules do match on a level.
    #[test]
    fn explain_without_side_effect_rules_reports_no_blind_spot() {
        let project = temp_project("explain-clear");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let explained = run_permissions(
            &root,
            &action(
                "explain",
                &[
                    "--tool",
                    "edit",
                    "--path",
                    "a.txt",
                    "--approval-mode",
                    "auto",
                ],
            ),
        )
        .expect("explain");

        assert_eq!(explained["unevaluated_rules"], json!([]));
        let summary = summary_text(&explained);
        assert!(
            !summary.contains("not evaluated"),
            "no side-effect rule is in this policy: {summary}"
        );

        let _ = std::fs::remove_dir_all(&project);
    }

    /// bc#7555: the request `explain` hands the evaluator must say where the
    /// workspace is and that `--path` is a path. Without both, the evaluator
    /// has no boundary to check and the answer is the rule table alone — the
    /// false green in the issue. Presentation only here; the engine crate
    /// proves the classification fires.
    #[test]
    fn explain_declares_the_workspace_boundary_for_path() {
        let project = temp_project("explain-boundary");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let with_path = request_from_args(
            &root,
            &[
                "--tool".to_string(),
                "look".to_string(),
                "--path".to_string(),
                "/somewhere/else/notes.md".to_string(),
            ],
        );
        assert_eq!(
            with_path.workspace_boundary,
            Some(WorkspaceBoundary {
                root: PathBuf::from(&root),
                declared_paths: vec!["/somewhere/else/notes.md".to_string()],
            })
        );

        // The host owns the workspace even when this request declares no path.
        let without_path = request_from_args(&root, &["--tool".to_string(), "look".to_string()]);
        assert_eq!(
            without_path.workspace_boundary,
            Some(WorkspaceBoundary {
                root: PathBuf::from(&root),
                declared_paths: Vec::new(),
            })
        );

        let explained = run_permissions(
            &root,
            &action(
                "explain",
                &["--tool", "look", "--path", "/somewhere/else/notes.md"],
            ),
        )
        .expect("explain");
        assert_eq!(
            explained["request"]["workspaceBoundary"]["root"],
            json!(root)
        );
        assert_eq!(
            explained["request"]["workspaceBoundary"]["declaredPaths"],
            json!(["/somewhere/else/notes.md"])
        );

        let _ = std::fs::remove_dir_all(&project);
    }

    /// bc#7555: an `allow` from `explain` must not read as a prediction. The
    /// output names the one gate it ran and every gate a live call is also
    /// screened by, in both the JSON and the summary, on every decision.
    #[test]
    fn explain_names_the_gates_it_did_and_did_not_run() {
        let project = temp_project("explain-gates");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let explained = run_permissions(
            &root,
            &action("explain", &["--tool", "look", "--approval-mode", "auto"]),
        )
        .expect("explain");

        let gates = explained["gates"].as_array().expect("gates");
        let evaluated: Vec<&str> = gates
            .iter()
            .filter(|gate| gate["evaluated"] == json!(true))
            .map(|gate| gate["gate"].as_str().expect("gate name"))
            .collect();
        let not_evaluated: Vec<&str> = gates
            .iter()
            .filter(|gate| gate["evaluated"] == json!(false))
            .map(|gate| gate["gate"].as_str().expect("gate name"))
            .collect();
        assert_eq!(evaluated, vec!["approval_policy"]);
        assert!(
            not_evaluated.contains(&"command_policy") && not_evaluated.contains(&"sandbox"),
            "the two gates the issue was lost to must be named: {not_evaluated:?}"
        );
        for gate in gates {
            assert!(
                gate["note"].as_str().is_some_and(|note| !note.is_empty()),
                "every gate says what it covers: {gate}"
            );
        }

        let summary = summary_text(&explained);
        assert!(
            summary.starts_with("Permission decision: allow"),
            "the decision line stays first: {summary}"
        );
        for gate in &not_evaluated {
            assert!(
                summary.contains(gate),
                "summary must name unevaluated gate {gate}: {summary}"
            );
        }
        assert!(
            summary.contains("does not speak for them"),
            "summary must say allow is not a prediction for those gates: {summary}"
        );

        // A deny is at least as strict live, so the summary stays on the
        // decision; the inventory remains in the JSON.
        run_permissions(
            &root,
            &action(
                "add",
                &[
                    "deny", "--id", "no-look", "--tool", "look", "--layer", "user",
                ],
            ),
        )
        .expect("add deny");
        let denied = run_permissions(
            &root,
            &action("explain", &["--tool", "look", "--approval-mode", "auto"]),
        )
        .expect("explain");
        assert_eq!(denied["decision"]["action"], json!("deny"));
        assert_eq!(denied["gates"], explained["gates"]);
        assert!(
            !summary_text(&denied).contains("Checked here"),
            "a deny needs no qualification: {}",
            summary_text(&denied)
        );

        let _ = std::fs::remove_dir_all(&project);
    }

    /// The gate inventory is held to the command module that emits live denials.
    /// Every gate name the run tool can put in a `burin.tool_policy_denial.v1`
    /// receipt must appear in `GATE_COVERAGE`, so a gate added to the product is
    /// either evaluated here or named as a blind spot — never silently absent.
    ///
    /// Same fixture-path idiom as the parity corpus in the engine crate.
    #[test]
    fn gate_inventory_names_every_run_tool_denial_gate() {
        let tools_harn = std::path::Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Sources/BurinCore/Resources/pipelines/lib/host/tools.harn"
        ));
        let facade = std::fs::read_to_string(tools_harn).expect("tools.harn");
        assert!(
            facade.contains("pub import \"./agent-run-tools\""),
            "the public tool surface must include the command policy module"
        );
        let command_harn = tools_harn.with_file_name("agent-run-tools.harn");
        let source = std::fs::read_to_string(command_harn).expect("agent-run-tools.harn");

        let mut emitted: Vec<&str> = source
            .match_indices("burin_tool_policy_denial(")
            .map(|(index, needle)| &source[index + needle.len()..])
            .filter_map(|rest| {
                let rest = rest.trim_start();
                let literal = rest.strip_prefix('"')?;
                literal.split('"').next()
            })
            .collect();
        emitted.sort_unstable();
        emitted.dedup();
        assert!(
            emitted.len() >= 3,
            "the scan found too few gates to be reading the pipeline: {emitted:?}"
        );

        let inventory: Vec<&str> = GATE_COVERAGE.iter().map(|gate| gate.gate).collect();
        for gate in &emitted {
            assert!(
                inventory.contains(gate),
                "run tool emits gate `{gate}` but `permissions explain` neither evaluates nor names it"
            );
        }
        assert!(
            inventory.contains(&"sandbox"),
            "the OS sandbox is not a pipeline gate and still has to be named"
        );
    }
}
