//! Tests for the `agent` subcommand's rung, budget, and receipt contracts.
//!
//! Split out of `engine.rs`, which reached the 1500-line cap. `#[path]` keeps
//! them a child of `engine` so `use super::*` still reaches its private items.

use super::*;

use burin_tui_host::CommandConsentPolicy;

use super::testing::{agent_args, EnvGuard};
use crate::engine_driver::command_consent_for;

#[test]
fn resolving_a_headless_worktree_records_inherited_trust_before_the_turn() {
    use burin_tui_permissions::permission_policy::{
        list_workspace_trust, record_workspace_trust, TrustDecision,
    };
    use burin_tui_util::test_env::EnvGuard;
    use std::process::Command;

    let guard = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_WORKSPACE_TRUST_PATH",
        "BURIN_TESTING",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
    ]);
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let parent = temp.path().join("checkout");
    let child = temp.path().join("feature");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir(&parent).unwrap();
    guard.set("BURIN_HOME", &home);
    guard.set(
        "BURIN_WORKSPACE_TRUST_PATH",
        home.join("workspace-trust.json"),
    );
    guard.set("BURIN_TESTING", "1");

    let git = |args: &[&str]| {
        let output = Command::new("git")
            .arg("-C")
            .arg(&parent)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    git(&["init"]);
    git(&[
        "-c",
        "user.name=Test",
        "-c",
        "user.email=test@example.invalid",
        "commit",
        "--allow-empty",
        "-m",
        "seed",
    ]);
    git(&["worktree", "add", "-b", "feature", child.to_str().unwrap()]);
    record_workspace_trust(
        parent.to_str().unwrap(),
        TrustDecision::Trust,
        "2026-01-01T00:00:00Z",
    )
    .unwrap();

    resolve_agent_workspace(child.to_str().unwrap(), true, false).unwrap();
    let recorded = list_workspace_trust();
    let canonical_child = std::fs::canonicalize(&child).unwrap();
    assert!(recorded["entries"].as_array().unwrap().iter().any(|entry| {
        entry["path"] == canonical_child.to_string_lossy().as_ref()
            && entry["trustLevel"] == "trusted"
            && entry["derivedFrom"]["operation"] == "git-worktree-open"
    }));
}

/// REGRESSION GUARD (#6254): the envelope must state which workspace the
/// run used. Without it the only mode-shaped field is `session_mode_id`,
/// which reports the ACP autonomy mode (`code` for every headless agent
/// run) and reads as a wrong answer to a question it was never asked.
#[test]
fn envelope_states_the_workspace_mode_it_ran_in() {
    for (mode, expected) in [
        (WorkspaceMode::Assistant, "assistant"),
        (WorkspaceMode::Project, "project"),
    ] {
        let mut value = Value::Object(Map::new());
        attach_workspace_mode(&mut value, mode);
        assert_eq!(value["workspace_mode"], Value::String(expected.to_string()));
    }
}

#[test]
fn large_budget_decouples_inactivity_below_wall() {
    // The bug: passing the same value for both bounds made
    // `remaining_wall <= prompt_turn_timeout` true from t=0, so the
    // inactivity guard could never fire — every frameless stall burned the
    // FULL budget. For a large budget (the case the decouple targets) the
    // inactivity bound must be STRICTLY below the wall so a wedge fails fast
    // at ~inactivity instead of consuming the whole budget.
    let args = AgentArgs {
        timeout: Some(1200),
        ..agent_args()
    };
    let timeouts = agent_turn_timeouts(&args).expect("valid timeouts");
    assert!(
        timeouts.inactivity < timeouts.wall_clock,
        "inactivity ({:?}) must be strictly below the wall budget ({:?})",
        timeouts.inactivity,
        timeouts.wall_clock,
    );
    assert_eq!(timeouts.wall_clock, Duration::from_secs(1200));
    assert_eq!(
        timeouts.inactivity,
        Duration::from_secs(DEFAULT_INACTIVITY_TIMEOUT_SECS)
    );
    assert_eq!(timeouts.deadline_source, AgentDeadlineSource::Explicit);
}

#[test]
fn boundary_budget_clamps_inactivity_to_the_wall() {
    // At a budget equal to the inactivity default the two tie: a single
    // healthy tool can legitimately run up to harn's ~300s per-tool ceiling,
    // so at a 300s budget the wall IS the fast-fail and no earlier
    // inactivity cut is safe. The decouple only helps strictly above 300s.
    let args = AgentArgs {
        timeout: Some(DEFAULT_INACTIVITY_TIMEOUT_SECS),
        ..agent_args()
    };
    let timeouts = agent_turn_timeouts(&args).expect("valid timeouts");
    assert_eq!(timeouts.inactivity, timeouts.wall_clock);
    assert_eq!(
        timeouts.inactivity,
        Duration::from_secs(DEFAULT_INACTIVITY_TIMEOUT_SECS)
    );
}

#[test]
fn tiny_budget_clamps_inactivity_to_the_wall() {
    // For a budget below the inactivity default the two collapse — the wall
    // is then the fast-fail, which is acceptable and matches prior behavior.
    let args = AgentArgs {
        timeout: Some(30),
        ..agent_args()
    };
    let timeouts = agent_turn_timeouts(&args).expect("valid timeouts");
    assert_eq!(timeouts.inactivity, timeouts.wall_clock);
    assert_eq!(timeouts.inactivity, Duration::from_secs(30));
}

#[test]
fn explicit_inactivity_flag_is_honored_and_clamped() {
    // An explicit shorter bound is honored verbatim...
    let args = AgentArgs {
        timeout: Some(1200),
        inactivity_timeout: Some(120),
        ..agent_args()
    };
    let timeouts = agent_turn_timeouts(&args).expect("valid timeouts");
    assert_eq!(timeouts.inactivity, Duration::from_secs(120));
    assert_eq!(timeouts.wall_clock, Duration::from_secs(1200));

    // ...but is still clamped to the wall when it exceeds the budget.
    let args = AgentArgs {
        timeout: Some(60),
        inactivity_timeout: Some(600),
        ..agent_args()
    };
    let timeouts = agent_turn_timeouts(&args).expect("valid timeouts");
    assert_eq!(timeouts.inactivity, timeouts.wall_clock);
    assert_eq!(timeouts.inactivity, Duration::from_secs(60));
}

#[test]
fn every_mode_fails_closed_on_a_raised_ask() {
    // bc#6524: a request reaching this host means the user's rules said
    // `ask`, and no mode can produce a human to answer it. `auto` is the
    // one that changed — it used to say yes to exactly the calls a rule had
    // singled out for review.
    for approve in [
        None,
        Some(""),
        Some("auto"),
        Some("prompt"),
        Some("prompt-writes"),
    ] {
        match permission_policy_for(approve, None) {
            PermissionPolicy::DenyAll(message) => assert!(
                message.contains("approval_unavailable"),
                "{approve:?}: denial must name the run-authority-shaped code"
            ),
            other => panic!("{approve:?} must fail closed, got {other:?}"),
        }
    }
}

#[test]
fn the_run_envelope_stays_approvable_under_auto() {
    // The other half of bc#6524, and the reason the two are separate
    // functions: if availability tracked the permission answer, failing
    // closed above would refuse every headless run at run authority before
    // a single tool call.
    assert!(approval_available_for(None));
    assert!(approval_available_for(Some("auto")));
    assert!(!approval_available_for(Some("prompt")));
    assert!(!approval_available_for(Some("prompt-writes")));
    // Choosing a resolver that can answer without a person IS the operator
    // authorizing the envelope up front; there is nobody else to ask.
    assert!(approval_available_for(Some("auto-review")));
    assert!(approval_available_for(Some("never")));
}

#[test]
fn auto_review_keeps_the_auto_edit_rule_set_and_swaps_the_answerer() {
    // The load-bearing pair. If `auto-review` carried the `Auto` overlay,
    // nothing would ever reach `ask`, the reviewer would never be
    // consulted, and the mode would still report itself as enabled -- the
    // exact failure this whole axis exists to make impossible.
    assert_eq!(
        approval_mode_for(Some("auto-review")),
        ApprovalMode::AutoEdit
    );
    assert_eq!(
        approval_resolver_for(Some("auto-review")),
        ApprovalResolver::AutoReview
    );
    // And the default, which must stay a person on every other rung.
    for word in [None, Some("auto"), Some("prompt"), Some("prompt-writes")] {
        assert_eq!(
            approval_resolver_for(word),
            ApprovalResolver::Host,
            "{word:?} must not silently acquire a non-human answerer"
        );
    }
    assert_eq!(
        approval_resolver_for(Some("never")),
        ApprovalResolver::AllowAll
    );
}

/// The typo refusal renders the same complete ladder as help.
#[test]
fn the_usage_line_for_a_typo_lists_every_rung() {
    let args = AgentArgs {
        approve: Some("promt".to_string()),
        ..agent_args()
    };
    let rendered = validate_agent_args(&args)
        .expect_err("a typo must not resolve")
        .to_string();
    for served in approval_rung_names() {
        assert!(
            rendered.contains(served),
            "{served} is on the ladder, so it belongs on the supported list; got {rendered}"
        );
    }
}

#[test]
fn an_unrecognized_approve_value_is_refused() {
    // Before this, `--approve` had no validation at all and
    // `ApprovalMode::parse` resolved every unknown value to `auto`, so a
    // typo in the strictest rung silently ran the most permissive rule set
    // in the product. A refusal is the only safe reading of a word nobody
    // defined.
    let args = AgentArgs {
        approve: Some("promt".to_string()),
        ..agent_args()
    };
    let error = validate_agent_args(&args).expect_err("a typo must not resolve");
    let rendered = error.to_string();
    assert!(
        rendered.contains("promt") && rendered.contains("auto-review"),
        "the refusal must name what was rejected and what is accepted; got {rendered}"
    );
    assert!(
        !rendered.contains("requires harn") && !rendered.contains("0.10."),
        "the refusal must not point at a Harn version nothing reads; got {rendered}"
    );
    assert!(
        approval_rung_names()
            .iter()
            .all(|name| rendered.contains(name)),
        "every rung this build serves must be offered; got {rendered}"
    );
    // `auto-review` is now ACCEPTED. It was refused while the loop half that
    // answers each `ask` shipped separately; this change installs that
    // answerer, so refusing the word would report a capability the build
    // has as one it lacks.
    for served in approval_rung_names() {
        let args = AgentArgs {
            approve: Some(served.to_string()),
            ..agent_args()
        };
        validate_agent_args(&args)
            .unwrap_or_else(|error| panic!("{served} is served and must validate: {error}"));
    }
    // Absent and empty stay valid: both mean "the caller named no rung".
    for accepted in [None, Some(String::new()), Some("auto".to_string())] {
        let args = AgentArgs {
            approve: accepted.clone(),
            ..agent_args()
        };
        validate_agent_args(&args)
            .unwrap_or_else(|error| panic!("{accepted:?} must be accepted: {error}"));
    }
}

#[test]
fn approval_policy_fixture_matches_headless_projection() {
    let fixture = approval_policy_vocabulary_fixture();
    assert_eq!(fixture["schemaVersion"].as_i64(), Some(6));
    let modes = fixture["approvalModes"].as_array().expect("approval modes");
    let ids: Vec<&str> = modes.iter().map(|mode| string_field(mode, "id")).collect();
    assert_eq!(ids, ["auto", "auto-edit", "prompt", "prompt-writes"]);

    // The default is one answer with one owner. Swift's owner is
    // `PermissionApprovalMode.interactiveDefault`; this crate's is the
    // constant below. Neither reads the other, so the fixture is the tie
    // and both surfaces assert against it.
    assert_eq!(
        string_field(&fixture, "defaultInteractiveMode"),
        burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE.as_str(),
    );
    // The rung carries the resolver as well as the tier: the IDE reads this
    // field to put the same reviewer in front of its person (bc#11259).
    assert_eq!(
        string_field(&fixture, "defaultInteractiveRung"),
        burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_RUNG,
    );
    // Headless keeps its own answer on purpose: with nobody to answer an
    // `ask`, the interactive default would refuse the run envelope.
    assert_eq!(
        string_field(&fixture, "defaultHeadlessApproveFlag"),
        burin_tui_permissions::permission_policy::DEFAULT_HEADLESS_APPROVAL_RUNG,
    );
    assert_eq!(approval_mode_for(None), ApprovalMode::Auto);
    assert_ne!(
        string_field(&fixture, "defaultHeadlessApproveFlag"),
        string_field(&fixture, "defaultInteractiveMode"),
    );

    // Every rule the fixture names for a mode is a rule this build's mode
    // layer actually emits, in order, with the same action and matcher
    // keys. Without this the column would only describe Swift, and the two
    // surfaces could diverge with the fixture still green.
    for mode in modes {
        let approval_mode = ApprovalMode::parse(string_field(mode, "id"));
        let emitted = burin_tui_permissions::permission_policy::mode_policy_rules(approval_mode);
        let expected = mode["modeRules"].as_array().expect("modeRules");
        assert_eq!(
            emitted.len(),
            expected.len(),
            "{}: rule count disagrees with the fixture",
            string_field(mode, "id")
        );
        for (rule, spec) in emitted.iter().zip(expected) {
            assert_eq!(rule.id, string_field(spec, "id"));
            assert_eq!(rule.action.as_str(), string_field(spec, "action"));
            let mut keys: Vec<&str> = rule.r#match.field_names();
            keys.sort_unstable();
            let mut want: Vec<&str> = spec["matchKeys"]
                .as_array()
                .expect("matchKeys")
                .iter()
                .map(|key| key.as_str().expect("matchKey"))
                .collect();
            want.sort_unstable();
            assert_eq!(keys, want, "{}: matcher keys disagree", rule.id);
        }
    }

    for mode in modes {
        let approve_flag = string_field(mode, "headlessApproveFlag");
        let expected = string_field(mode, "headlessPermissionPolicy");
        match (expected, permission_policy_for(Some(approve_flag), None)) {
            ("deny_all_without_ui", PermissionPolicy::DenyAll(message)) => {
                assert!(message.contains("approval_unavailable"));
            }
            (expected, actual) => panic!(
                "unexpected headless policy for {approve_flag}: expected {expected}, got {actual:?}"
            ),
        }
        // The column that still varies by mode, and the one that keeps the
        // run-authority gate behaving exactly as it did (bc#6524).
        let available = approval_available_for(Some(approve_flag));
        assert_eq!(
            mode["headlessApprovalAvailable"].as_bool(),
            Some(available),
            "{approve_flag}: run-envelope availability disagrees with the fixture"
        );
        // The THIRD answer: how a Harn command-policy consent request is
        // settled. It rides on run authority, not on the permission policy,
        // so the fixture records it as its own column rather than letting a
        // reader infer it from the one above.
        let expected_consent =
            match command_consent_for(available, burin_tui_host::EscapingLabelPolicy::default()) {
                CommandConsentPolicy::AuthorizedWorkspace(_) => "authorized_workspace_envelope",
                CommandConsentPolicy::FollowPermissionPolicy => "follow_permission_policy",
            };
        assert_eq!(
            string_field(mode, "headlessCommandConsent"),
            expected_consent,
            "{approve_flag}: command-consent answer disagrees with the fixture"
        );
    }

    let actions = fixture["policyActions"].as_array().expect("policy actions");
    let action_ids: Vec<&str> = actions
        .iter()
        .map(|action| string_field(action, "id"))
        .collect();
    assert_eq!(action_ids, ["allow", "ask", "deny"]);
}

fn approval_policy_vocabulary_fixture() -> Value {
    let path = std::path::Path::new(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../Sources/BurinCore/Resources/approval-policy-vocabulary.fixture.json"
    ));
    serde_json::from_str(&std::fs::read_to_string(path).expect("approval policy fixture"))
        .expect("approval policy fixture json")
}

fn string_field<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key]
        .as_str()
        .unwrap_or_else(|| panic!("missing {key}"))
}

/// bc#8378. The approval ladder is the one owner of every rung the product
/// spells; this holds the cross-surface fixture to it as an exact census.
///
/// Split from the mode projection above on purpose. That test walks the
/// fixture's `approvalModes` and can only ever check what the fixture
/// already lists, so a rung the ladder gained and the fixture never heard
/// about read as agreement. Two of the six rungs were exactly that.
#[test]
fn the_fixture_carries_every_rung_the_ladder_spells() {
    let fixture = approval_policy_vocabulary_fixture();
    // bc#8378 bullet 4. The eval harness runs its trials at a rung of its
    // own -- `auto-review`, which is neither the interactive default nor the
    // headless one -- and while that word lived only as a literal in
    // `scripts/lib/tui-headless.harn` it was a fifth answer to a question
    // that already had an owner. Naming it here does not make the three
    // defaults equal, which they should not be: it makes the ladder the
    // place all three are decided, so a reader can see why they differ and
    // a rename cannot leave the eval spelling a rung that no longer exists.
    let eval_rung = string_field(&fixture, "defaultEvalApproveRung");
    let resolved_eval_rung = burin_tui_permissions::permission_policy::approval_rung(eval_rung)
        .expect("the eval default must be a rung this build spells");
    assert_eq!(resolved_eval_rung.name, eval_rung);
    // The property that makes it the right choice for an eval, and the one
    // a future edit would quietly break: the rule set a person runs by
    // default stays live, so calls still reach `ask` and a denial is
    // something a trial can observe. Under `auto` it never could.
    assert_eq!(resolved_eval_rung.mode, ApprovalMode::AutoEdit);
    assert_eq!(
        eval_rung,
        burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_RUNG,
        "an eval trial runs the rung a person gets by default"
    );
    assert_ne!(
        eval_rung,
        string_field(&fixture, "defaultHeadlessApproveFlag"),
        "if these ever agree, delete one of them rather than keeping two names"
    );

    // The rung census, in BOTH directions. The `approvalModes` loop below
    // walks whatever the fixture lists, so a rung the ladder gains and the
    // fixture never hears about would read as agreement -- absence as
    // success. `auto-review` and `never` were exactly that: two of the six
    // rungs, differing from their neighbours only in the resolver, and the
    // resolver axis appeared in no cross-surface contract at all.
    let ladder = burin_tui_permissions::permission_policy::approval_ladder_rows();
    let fixture_rungs = fixture["approvalRungs"]
        .as_array()
        .expect("the fixture must carry the rung table");
    let fixture_names: Vec<&str> = fixture_rungs
        .iter()
        .map(|rung| string_field(rung, "name"))
        .collect();
    let ladder_names: Vec<&str> = ladder.iter().map(|(_, rung)| rung.name).collect();
    assert_eq!(
        fixture_names, ladder_names,
        "every rung on the ladder is named in the fixture, in order, and nothing else is"
    );

    for (row, (spellings, rung)) in fixture_rungs.iter().zip(&ladder) {
        assert_eq!(
            string_field(row, "mode"),
            rung.mode.as_str(),
            "{}",
            rung.name
        );
        assert_eq!(
            string_field(row, "resolver"),
            rung.resolver.as_str(),
            "{}",
            rung.name
        );
        assert_eq!(
            row["authorizesRunEnvelope"].as_bool(),
            Some(rung.authorizes_run_envelope),
            "{}",
            rung.name
        );
        // bc#8752. The prose a surface shows is part of the rung, not part of
        // the surface. While it was not, the terminal app's own four-entry
        // table was the only description of a six-rung ladder.
        assert_eq!(string_field(row, "summary"), rung.summary, "{}", rung.name);
        assert_eq!(
            row["offerInteractively"].as_bool(),
            Some(rung.offer_interactively),
            "{}",
            rung.name
        );
        let want: Vec<&str> = spellings.to_vec();
        let got: Vec<&str> = row["spellings"]
            .as_array()
            .expect("spellings")
            .iter()
            .map(|word| word.as_str().expect("spelling"))
            .collect();
        assert_eq!(got, want, "{}: accepted spellings disagree", rung.name);
        // Not a restatement of the line above. A spelling can be listed on
        // both sides and still be refused by `validate_agent_args`, which
        // is the only reason an operator's word reaches the ladder at all.
        for word in &got {
            let args = AgentArgs {
                approve: Some((*word).to_string()),
                ..agent_args()
            };
            validate_agent_args(&args)
                .unwrap_or_else(|error| panic!("--approve {word} must be accepted: {error}"));
            assert_eq!(approval_rung_for(Some(word)).name, rung.name);
        }
    }
}

#[test]
fn dry_run_is_a_supported_agent_flag() {
    let mut args = agent_args();
    args.dry_run = true;
    validate_agent_args(&args).expect("dry-run should be accepted");
}

#[test]
fn unsupported_agent_flags_fail_loudly() {
    let mut args = agent_args();
    args.mode = "plan".to_string();
    assert!(validate_agent_args(&args)
        .expect_err("mode should fail")
        .to_string()
        .contains("--mode=plan"));
}

#[test]
fn review_mode_is_served_and_requires_a_receipt_path() {
    let mut args = agent_args();
    args.mode = "review".to_string();
    assert!(validate_agent_args(&args)
        .expect_err("review without --receipt should fail")
        .to_string()
        .contains("--receipt"));
    args.receipt = Some("/tmp/review.json".to_string());
    validate_agent_args(&args).expect("review with a receipt path is served");
}

#[test]
fn a_receipt_path_without_review_mode_is_refused() {
    // The negative control for the flag pairing. Accepting `--receipt` on an
    // ordinary agent run would promise a file nothing writes.
    let mut args = agent_args();
    args.receipt = Some("/tmp/review.json".to_string());
    assert!(validate_agent_args(&args)
        .expect_err("--receipt outside review mode should fail")
        .to_string()
        .contains("--mode=review"));
}

#[test]
fn a_missing_review_receipt_is_a_failure_not_a_clean_review() {
    // The load-bearing negative. If an absent receipt were tolerated, every
    // review whose model never called `emit_review` would report success
    // with no findings -- indistinguishable from a genuinely clean pull
    // request, which is the exact confusion this mode exists to prevent.
    let mut value = json!({});
    let error = assert_review_receipt("/tmp/burin-no-such-review-receipt.json", &mut value, None)
        .expect_err("an absent receipt must fail the run");
    assert!(error.to_string().contains("NOT the same as a clean review"));
}

#[test]
fn a_turn_that_already_stopped_is_not_judged_by_its_missing_receipt() {
    // The pair to the negative above. Same absent receipt, same path; the
    // only difference is that this turn carries a classified stop. Before
    // this, both answered "no findings artifact", and the runner turned the
    // second one into `loop_exit_untagged` -- so a review killed by the
    // inactivity watchdog read as a review that inexplicably said nothing,
    // and the cause was reachable only from the run receipt in the artifact.
    let mut value = json!({});
    assert_review_receipt(
        "/tmp/burin-no-such-review-receipt.json",
        &mut value,
        Some("agent_timeout"),
    )
    .expect("a stopped turn defers to its own classified stop");
    assert_eq!(
        value.get("review_receipt"),
        None,
        "deferring must not invent a receipt"
    );
}

/// A version string this host does not interpret, on purpose.
///
/// The receipt's schema version has one owner, `review-receipt.harn`. These
/// tests use a string no surface declares so that a version bump on the
/// owning side can never make them red, and so a re-check reintroduced here
/// would fail them immediately.
const UNINTERPRETED_SCHEMA: &str = "schema-string-this-host-does-not-interpret";

#[test]
fn a_receipt_whose_version_this_host_does_not_know_is_still_accepted() {
    // The negative control for the shape-based decision. This host used to compare the
    // receipt's version against a copy of its own, so a review running the
    // merge base's binary against the head's pipelines refused every receipt
    // the moment the head bumped that string. Nothing here may resolve the
    // version again: the owning surface validates meaning, and this host
    // checks only what it legitimately resolves, which is the mode.
    let dir = std::env::temp_dir().join("burin-review-receipt-unknown-version-test");
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join("receipt.json");
    std::fs::write(
        &path,
        json!({"schema": "burin.review_findings.v999", "mode": "review", "findings": []})
            .to_string(),
    )
    .expect("write receipt");
    let mut value = json!({});
    assert_review_receipt(path.to_str().expect("utf8 path"), &mut value, None)
        .expect("a version this host does not own is not this host's to refuse");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_receipt_naming_another_mode_fails_the_run() {
    // Proves the second half of the mode-fallback defense. `normalize_mode`
    // silently returns `agent` for an unrecognized word, so the only way to
    // know review mode actually ran is to read what the receipt says ran.
    let dir = std::env::temp_dir().join("burin-review-receipt-mode-test");
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join("receipt.json");
    std::fs::write(
        &path,
        json!({"schema": UNINTERPRETED_SCHEMA, "mode": "agent"}).to_string(),
    )
    .expect("write receipt");
    let mut value = json!({});
    let error = assert_review_receipt(path.to_str().expect("utf8 path"), &mut value, None)
        .expect_err("a receipt from another mode must fail the run");
    assert!(error.to_string().contains("executed as"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_well_formed_review_receipt_is_attached_to_the_envelope() {
    // The positive control. Without it the three assertions above could all
    // pass while `assert_review_receipt` rejected every receipt ever written.
    let dir = std::env::temp_dir().join("burin-review-receipt-ok-test");
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join("receipt.json");
    std::fs::write(
        &path,
        json!({"schema": UNINTERPRETED_SCHEMA, "mode": "review", "findings": []}).to_string(),
    )
    .expect("write receipt");
    let mut value = json!({});
    assert_review_receipt(path.to_str().expect("utf8 path"), &mut value, None)
        .expect("a well-formed receipt is accepted");
    assert_eq!(value["review_receipt"]["receipt"]["mode"], json!("review"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn zero_wall_clock_timeout_fails_before_deadline_projection() {
    let mut args = agent_args();
    args.timeout = Some(0);
    assert!(agent_turn_timeouts(&args)
        .expect_err("zero timeout should fail")
        .to_string()
        .contains("--timeout must be a positive integer"));
}

#[test]
fn zero_inactivity_timeout_is_refused_rather_than_spun_on() {
    let mut args = agent_args();
    args.inactivity_timeout = Some(0);
    assert!(agent_turn_timeouts(&args)
        .expect_err("zero inactivity bound should fail")
        .to_string()
        .contains("--inactivity-timeout must be a positive integer"));

    // The control: a positive bound still resolves, so the guard above
    // cannot pass by refusing every value.
    let mut args = agent_args();
    args.inactivity_timeout = Some(30);
    assert_eq!(
        agent_turn_timeouts(&args)
            .expect("a positive inactivity bound resolves")
            .inactivity,
        Duration::from_secs(30)
    );
}

#[test]
fn timeout_larger_than_harn_integer_range_fails_before_projection() {
    let mut args = agent_args();
    args.timeout = Some(MAX_HARN_TIMEOUT_SECS + 1);
    assert!(agent_turn_timeouts(&args)
        .expect_err("out-of-range timeout should fail")
        .to_string()
        .contains("fits Harn's signed-millisecond boundary"));
}

/// THE FALSIFIER FOR THE REVIEW-FAILURE ACCOUNT (bc#8770).
///
/// When a review writes no receipt, `turn_evidence` is the entire account a
/// reader gets. On #8770 it said `tools_used=[emit_review, look, run, search]`
/// with a terminal naming a policy budget, and both halves misled: the model
/// had called `emit_review` twenty-one times and been refused every time, and
/// the run stopped at 29 iterations against an opening grant of 36, so no
/// budget was exhausted at all.
///
/// Deduped names cannot distinguish one attempt from twenty-one, and those are
/// different defects needing different fixes. The contradictory terminal has
/// to announce itself rather than let a reader adopt whichever field matches
/// their hypothesis.
#[test]
fn a_review_failure_account_shows_repeat_attempts_and_a_contradictory_terminal() {
    let events: Vec<Value> =
        std::iter::repeat_with(|| serde_json::json!({"tool_name": "emit_review"}))
            .take(21)
            .chain(std::iter::once(serde_json::json!({"tool_name": "look"})))
            .collect();
    let value = serde_json::json!({
        "tool_call_events": events,
        "terminal": {"kind": "policy_budget", "reason": "natural", "owner": "policy"},
        "terminal_class": "generic_throw",
        "usage": {"iteration_attempts": 29, "llm_calls": 29},
        "assistant_text": "",
    });

    let account = turn_evidence(&value);

    assert!(
        account.contains("emit_review x21"),
        "the account must show that the terminal tool was reached twenty-one times, \
         not once; got:\n{account}",
    );
    assert!(
        account.contains("look") && !account.contains("look x"),
        "a tool called once keeps its bare name; got:\n{account}",
    );
    assert!(
        account.contains("CONTRADICTORY"),
        "a terminal claiming a policy budget and a thrown exception at once must say \
         so rather than letting a reader pick one; got:\n{account}",
    );
    assert!(
        account.contains("UNKNOWN"),
        "and it must say the cause is unknown from this record, got:\n{account}",
    );
}

/// NEGATIVE CONTROL: a coherent terminal is not decorated.
///
/// Without this the warning could be printed on every failure, which would
/// make it noise and teach readers to skip the one line that matters.
#[test]
fn a_coherent_terminal_carries_no_contradiction_warning() {
    let value = serde_json::json!({
        "tool_call_events": [serde_json::json!({"tool_name": "look"})],
        "terminal": {"kind": "natural", "reason": "natural", "owner": "agent"},
        "terminal_class": Value::Null,
        "usage": {"iteration_attempts": 3, "llm_calls": 3},
        "assistant_text": "done",
    });

    let account = turn_evidence(&value);

    assert!(
        !account.contains("CONTRADICTORY"),
        "a terminal whose fields agree must read plainly; got:\n{account}",
    );
    // A policy stop that was genuinely a policy stop is also not a contradiction.
    let budget = serde_json::json!({
        "tool_call_events": [],
        "terminal": {"kind": "policy_budget", "reason": "max_iterations"},
        "terminal_class": "policy_budget",
        "usage": {"iteration_attempts": 44, "llm_calls": 44},
        "assistant_text": "",
    });
    assert!(
        !turn_evidence(&budget).contains("CONTRADICTORY"),
        "a real budget cut reported as one is not a contradiction",
    );
}

/// A replay that goes live after its prefix needs the provider key a live run
/// needs; a pure replay runs with no key at all. Both halves go through the
/// one resolver the `agent` subcommand calls before it spawns the engine.
#[test]
fn only_a_replay_that_goes_live_requires_the_provider_key() {
    use burin_tui_util::test_env::EnvGuard;

    let guard = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "BURIN_REPLAY_TAIL_TEST_API_KEY",
    ]);
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.remove("BURIN_REPLAY_TAIL_TEST_API_KEY");
    let catalog = project.path().join("provider-catalog.json");
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
        &catalog,
        &serde_json::json!({
            "providers": [{
                "id": "replaytail",
                "classification": "hosted",
                "auth": {
                    "style": "bearer",
                    "env": ["BURIN_REPLAY_TAIL_TEST_API_KEY"],
                    "required": true
                }
            }],
            "models": [{ "id": "replay-tail-model", "provider": "replaytail" }],
            "aliases": [{
                "name": "replay-tail",
                "model_id": "replay-tail-model",
                "provider": "replaytail"
            }],
            "variants": [],
            "qc_defaults": {}
        })
        .to_string(),
    );
    guard.set("BURIN_PROVIDER_CATALOG", &catalog);
    let root = project.path().to_string_lossy().into_owned();
    let fixture = project.path().join("prefix.jsonl");

    resolve_agent_model(
        &root,
        Some("replay-tail"),
        &LlmMockMode::Replay(fixture.clone()),
    )
    .expect("a pure replay must run with no provider key");

    for mode in [LlmMockMode::ReplayThenLive(fixture), LlmMockMode::Off] {
        let error = resolve_agent_model(&root, Some("replay-tail"), &mode)
            .expect_err("a run that reaches the provider must preflight its key");
        assert!(
            error.to_string().contains("BURIN_REPLAY_TAIL_TEST_API_KEY"),
            "{mode:?} must name the missing key: {error}"
        );
    }
}

#[test]
fn invocation_read_root_refuses_files_missing_and_broad_directories_before_model_preflight() {
    let project = tempfile::tempdir().unwrap();
    let file = project.path().join("not-a-directory");
    std::fs::write(&file, "fixture").unwrap();
    let broad = project.path().ancestors().last().unwrap();
    for (path, expected) in [
        (file.clone(), "not a directory"),
        (project.path().join("missing"), "--read-root"),
        (broad.to_path_buf(), "too broad"),
    ] {
        let args = AgentArgs {
            read_roots: vec![path.to_string_lossy().into_owned()],
            model: Some("not-a-real-model".into()),
            ..agent_args()
        };
        let error = run_agent(project.path().to_str().unwrap(), true, &args, None).unwrap_err();
        assert!(error.to_string().contains(expected), "{error:#}");
    }
}

#[test]
fn studio_read_roots_are_admitted_before_recording_and_branch_restore() {
    const WORKER: &str = "BURIN_TEST_STUDIO_READ_ROOTS";
    const COMPLETE: &str = "studio read-root case completed";
    if std::env::var_os(WORKER).is_some() {
        studio_read_roots_case();
        println!("{COMPLETE}");
        return;
    }
    // Unrelated parallel tests can fork with the seed lease open and retain
    // it until exec. Harn's saved-workspace tests isolate this same boundary.
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "subcommands::engine::tests::studio_read_roots_are_admitted_before_recording_and_branch_restore",
            "--nocapture",
        ])
        .env(WORKER, "1")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{stdout}\n{stderr}");
    assert!(stdout.lines().any(|line| line == COMPLETE), "{stdout}");
}

fn studio_read_roots_case() {
    let guard = EnvGuard::new(&["HOME", "BURIN_HOME", "BURIN_CACHE_DISABLE"]);
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let project = temp.path().join("repo/app");
    let shared = temp.path().join("repo/shared");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(&shared).unwrap();
    std::fs::write(project.join("input.txt"), "original workspace").unwrap();
    guard.set("HOME", &home);
    guard.set("BURIN_HOME", home.join(".burin"));
    let expected = shared
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let tape = temp.path().join("recording");
    let mut args = AgentArgs {
        read_roots: vec!["../shared".into()],
        record_tape: Some(tape.to_string_lossy().into_owned()),
        ..agent_args()
    };
    let mut root = project.to_string_lossy().into_owned();
    let mut recording = prepare_studio_invocation(&mut args, &mut root)
        .unwrap()
        .expect("recording must start");
    assert_ne!(Path::new(&root), project.as_path());
    assert_eq!(args.read_roots, vec![expected.clone()]);
    let config = crate::engine_driver::agent_turn_engine_config(
        BudgetConfig::resolve().unwrap(),
        args.sandbox_profile.as_deref(),
        args.mode.trim(),
        Path::new(&root),
        &args.read_roots,
    )
    .unwrap();
    assert!(config.sandbox.external_read_roots.contains(&expected));
    recording.finish(None);
    drop(recording);

    let mut branch = AgentArgs {
        read_roots: vec!["../shared".into()],
        branch_from: Some(tape.to_string_lossy().into_owned()),
        live_after: Some(0),
        ..agent_args()
    };
    let mut branch_root = project.to_string_lossy().into_owned();
    let error = prepare_studio_invocation(&mut branch, &mut branch_root)
        .err()
        .expect("an empty recording cannot be branched");
    assert!(
        format!("{error:#}").contains("recorded model call"),
        "{error:#}"
    );
    assert_eq!(branch.read_roots, vec![expected]);
}

#[test]
fn invalid_studio_read_root_refuses_before_recording_or_branch_side_effects() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().join("project");
    std::fs::create_dir(&project).unwrap();
    for branch in [false, true] {
        let destination = temp.path().join(if branch { "branch" } else { "record" });
        let args = AgentArgs {
            read_roots: vec!["../missing".into()],
            record_tape: Some(destination.to_string_lossy().into_owned()),
            branch_from: branch.then(|| {
                temp.path()
                    .join("missing-baseline")
                    .to_string_lossy()
                    .into_owned()
            }),
            live_after: branch.then_some(0),
            ..agent_args()
        };
        let error = run_agent(project.to_str().unwrap(), true, &args, None).unwrap_err();
        assert!(error.to_string().contains("--read-root"), "{error:#}");
        assert!(!destination.exists(), "invalid roots must not create a run");
    }
}
