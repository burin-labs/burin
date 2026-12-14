//! Name WHY a turn stopped at an iteration ceiling.
//!
//! A `budget_exhausted` label says a ceiling was hit; it never says whether the
//! ceiling was ever raised. That is the difference between an agent that used
//! its whole budget and a harness that cut it at the opening floor, and it read
//! identically in the eval artifact until the loop began exposing its budget
//! decisions.
//!
//! Absence is kept legible on purpose. `decisions` is `None` when the loop did
//! not report, and the receipt says so in its own field rather than emitting an
//! empty list — an unreported budget must never read as "no cut happened".

use std::path::Path;

use serde_json::Value;

/// Complete the envelope only after its canonical run record is materialized.
pub fn complete_from_run_record(envelope: &mut Value, path: &Path, session_id: &str) {
    let record = burin_tui_engine::load_run_record(path);
    let source = match &record {
        Ok(record) if record.id != session_id => DecisionsSource::RecordIdentityMismatch,
        Ok(_) => DecisionsSource::HarnRunRecord,
        Err(_) if matches!(std::fs::metadata(path), Err(error) if error.kind() == std::io::ErrorKind::NotFound) => {
            DecisionsSource::RecordMissing
        }
        Err(_) => DecisionsSource::RecordUnreadable,
    };
    let record = record.ok().filter(|record| record.id == session_id);
    let metadata = record
        .as_ref()
        .map(|record| serde_json::json!({"metadata": record.metadata}));
    let terminal = record
        .as_ref()
        .and_then(|record| record.metadata.get("terminal"));
    let budget_stopped = terminal
        .and_then(|terminal| terminal.get("kind"))
        .and_then(Value::as_str)
        == Some("policy_budget");
    let mut attribution = attribution_from_run_record(metadata.as_ref(), budget_stopped);
    if source != DecisionsSource::HarnRunRecord {
        attribution.source = source;
    }
    let Some(object) = envelope.as_object_mut() else {
        return;
    };
    object.insert("harn_run_record_path".to_string(), serde_json::json!(path));
    object.insert(
        "budget_decisions".to_string(),
        attribution.decisions.unwrap_or(Value::Null),
    );
    object.insert(
        "budget_decisions_source".to_string(),
        serde_json::json!(attribution.source.as_str()),
    );
    object.insert(
        "cut_attribution".to_string(),
        serde_json::json!(attribution.cut_attribution),
    );
    object.insert(
        "adaptive_budget".to_string(),
        record
            .as_ref()
            .and_then(|record| record.metadata.get("adaptive_budget"))
            .cloned()
            .unwrap_or(Value::Null),
    );
    object.insert(
        "budget_ending_ceiling".to_string(),
        if budget_stopped {
            terminal
                .and_then(|terminal| terminal.get("reason"))
                .cloned()
                .unwrap_or(Value::Null)
        } else {
            Value::Null
        },
    );
}

/// Where the budget decisions came from, so a reader can tell an unreported
/// budget from a reported one with nothing to say.
///
/// THE UNAVAILABLE CASES ARE SEPARATE ON PURPOSE. One `unavailable` covering
/// all of them is what hid this for however long it ran: every production
/// review reported `unavailable`, and because the word could equally mean "the
/// loop had nothing to say", nobody could tell it meant "the reader never got
/// the file". Three causes need three different fixes and two different
/// owners, so they get three names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DecisionsSource {
    /// Harn's run record carried `adaptive_budget`.
    HarnRunRecord,
    /// No file at the run record's path. A Burin plumbing fault.
    RecordMissing,
    /// A file that could not be read or parsed. A Burin plumbing fault.
    RecordUnreadable,
    /// The loaded record belongs to a different session.
    RecordIdentityMismatch,
    /// The record was read and carries no `adaptive_budget`, though the loop
    /// options asked for one. The only case that implicates the loop rather
    /// than this side of the wire.
    RecordWithoutBudget,
}

impl DecisionsSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HarnRunRecord => "harn_run_record",
            Self::RecordMissing => "record_missing",
            Self::RecordUnreadable => "record_unreadable",
            Self::RecordIdentityMismatch => "record_identity_mismatch",
            Self::RecordWithoutBudget => "record_without_budget",
        }
    }
}

/// What the loader found, so the attribution can name the cause instead of
/// collapsing every failure into one absent value.
#[derive(Clone, Copy, Debug)]
pub enum RecordLoad<'a> {
    Missing,
    Unreadable,
    Loaded(&'a Value),
}

/// The budget facts a receipt reports, read from one run record.
#[derive(Clone, Debug)]
pub struct BudgetAttribution {
    pub decisions: Option<Value>,
    pub cut_attribution: Option<String>,
    source: DecisionsSource,
}

impl Default for BudgetAttribution {
    fn default() -> Self {
        Self {
            decisions: None,
            cut_attribution: None,
            source: DecisionsSource::RecordMissing,
        }
    }
}

impl BudgetAttribution {
    pub fn source(&self) -> DecisionsSource {
        self.source
    }
}

/// A stop at the opening floor with no extension granted: the harness cut the
/// turn, the agent did not spend a full budget.
const ITERATION_FLOOR_CUT: &str = "harness_cut:iteration_floor";

/// Read `adaptive_budget` out of a Harn run record.
///
/// `budget_stopped` is the caller's own fact — the turn ended on a budget
/// terminal — and gates the attribution: a natural finish that happened to sit
/// at the floor is not a cut.
pub fn attribution_from_run_record(
    record: Option<&Value>,
    budget_stopped: bool,
) -> BudgetAttribution {
    attribution_from_record_load(
        match record {
            Some(value) => RecordLoad::Loaded(value),
            None => RecordLoad::Missing,
        },
        budget_stopped,
    )
}

/// As [`attribution_from_run_record`], but told why there is no record so the
/// receipt can name a plumbing fault separately from a silent loop.
pub fn attribution_from_record_load(
    load: RecordLoad<'_>,
    budget_stopped: bool,
) -> BudgetAttribution {
    let record = match load {
        RecordLoad::Missing => {
            return BudgetAttribution {
                source: DecisionsSource::RecordMissing,
                ..Default::default()
            }
        }
        RecordLoad::Unreadable => {
            return BudgetAttribution {
                source: DecisionsSource::RecordUnreadable,
                ..Default::default()
            }
        }
        RecordLoad::Loaded(value) => value,
    };
    let Some(budget) = find_adaptive_budget(record) else {
        return BudgetAttribution {
            source: DecisionsSource::RecordWithoutBudget,
            ..Default::default()
        };
    };
    let decisions = budget
        .get("decisions")
        .filter(|value| value.is_array())
        .cloned();
    let extensions_used = budget
        .get("extensions_used")
        .and_then(Value::as_i64)
        .unwrap_or(-1);
    let initial = budget.get("initial").and_then(Value::as_i64);
    let final_limit = budget.get("final_limit").and_then(Value::as_i64);
    let cut_at_floor = decisions.is_some()
        && budget_stopped
        && extensions_used == 0
        && initial.is_some()
        && initial == final_limit;
    let source = if decisions.is_some() {
        DecisionsSource::HarnRunRecord
    } else {
        // An `adaptive_budget` with no `decisions` array is the loop declining
        // to report, which is the loop's fact, not a read failure.
        DecisionsSource::RecordWithoutBudget
    };
    BudgetAttribution {
        decisions,
        cut_attribution: cut_at_floor.then(|| ITERATION_FLOOR_CUT.to_string()),
        source,
    }
}

/// The canonical session projection owns this field in run-record metadata.
fn find_adaptive_budget(record: &Value) -> Option<&Value> {
    record
        .pointer("/metadata/adaptive_budget")
        .filter(|budget| budget.is_object())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn finalized_projection_replaces_missing_evidence_and_rejects_other_sessions() {
        let root = tempfile::tempdir().expect("record directory");
        let path = root.path().join("selected.json");
        let mut envelope = json!({"completed": true, "terminal": {"kind": "done"}});
        complete_from_run_record(&mut envelope, &path, "selected");
        assert_eq!(envelope["budget_decisions_source"], "record_missing");
        assert!(envelope["budget_decisions"].is_null());

        std::fs::write(&path, b"{").expect("damaged record");
        complete_from_run_record(&mut envelope, &path, "selected");
        assert_eq!(envelope["budget_decisions_source"], "record_unreadable");

        let mut record = burin_tui_engine::RunRecord {
            id: "other-session".to_string(),
            ..Default::default()
        };
        record.metadata.insert(
            "adaptive_budget".to_string(),
            json!({
                "mode": "adaptive", "initial": 22, "max": 140, "final_limit": 30,
                "extensions_used": 1,
                "decisions": [{"iteration": 22, "action": "extend", "old_limit": 22,
                    "new_limit": 30, "reason": "progress", "status": "running"}],
            }),
        );
        record.metadata.insert(
            "terminal".to_string(),
            json!({
                "kind": "policy_budget", "reason": "max_iterations",
            }),
        );
        std::fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
        complete_from_run_record(&mut envelope, &path, "selected");
        assert_eq!(
            envelope["budget_decisions_source"],
            "record_identity_mismatch"
        );
        assert!(envelope["adaptive_budget"].is_null());

        record.id = "selected".to_string();
        std::fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
        complete_from_run_record(&mut envelope, &path, "selected");
        assert_eq!(envelope["budget_decisions_source"], "harn_run_record");
        assert_eq!(envelope["adaptive_budget"]["final_limit"], 30);
        assert_eq!(envelope["budget_decisions"][0]["new_limit"], 30);
        assert_eq!(envelope["budget_ending_ceiling"], "max_iterations");
        assert_eq!(
            envelope["completed"], true,
            "projection cannot change completion"
        );
        assert_eq!(envelope["terminal"]["kind"], "done");

        record
            .metadata
            .insert("terminal".to_string(), json!({"kind": "provider_error"}));
        std::fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
        complete_from_run_record(&mut envelope, &path, "selected");
        assert!(envelope["budget_ending_ceiling"].is_null());
        assert_eq!(envelope["adaptive_budget"]["final_limit"], 30);
    }

    fn record(extensions_used: i64, initial: i64, final_limit: i64) -> Value {
        json!({
            "metadata": {
                "adaptive_budget": {
                    "mode": "adaptive",
                    "initial": initial,
                    "max": 96,
                    "final_limit": final_limit,
                    "extensions_used": extensions_used,
                    "decisions": [{"iteration": 24, "granted": false, "reason": "no_net_advance"}],
                }
            }
        })
    }

    #[test]
    fn a_budget_stop_at_the_opening_floor_is_named_a_harness_cut() {
        let attribution = attribution_from_run_record(Some(&record(0, 24, 24)), true);
        assert_eq!(
            attribution.cut_attribution.as_deref(),
            Some(ITERATION_FLOOR_CUT)
        );
        assert!(attribution.decisions.is_some());
        assert_eq!(attribution.source(), DecisionsSource::HarnRunRecord);
    }

    /// The direction control. A turn that DID earn extensions and then hit the
    /// ceiling spent its budget; calling that a harness cut would make the
    /// label useless for the thing it exists to separate.
    #[test]
    fn a_budget_stop_after_extensions_is_not_a_floor_cut() {
        let attribution = attribution_from_run_record(Some(&record(9, 24, 96)), true);
        assert_eq!(attribution.cut_attribution, None);
        assert!(attribution.decisions.is_some());
    }

    #[test]
    fn a_natural_stop_at_the_floor_is_not_a_cut() {
        let attribution = attribution_from_run_record(Some(&record(0, 24, 24)), false);
        assert_eq!(attribution.cut_attribution, None);
    }

    #[test]
    fn malformed_decisions_are_unmeasured_but_an_empty_array_is_measured() {
        for malformed in [
            Value::Null,
            json!(false),
            json!(0),
            json!("decisions"),
            json!({}),
        ] {
            let mut record = record(0, 24, 24);
            record["metadata"]["adaptive_budget"]["decisions"] = malformed;
            let attribution = attribution_from_run_record(Some(&record), true);
            assert_eq!(attribution.source(), DecisionsSource::RecordWithoutBudget);
            assert!(attribution.decisions.is_none());
            assert!(attribution.cut_attribution.is_none());
        }
        let mut record = record(0, 24, 24);
        record["metadata"]["adaptive_budget"]["decisions"] = json!([]);
        let attribution = attribution_from_run_record(Some(&record), true);
        assert_eq!(attribution.source(), DecisionsSource::HarnRunRecord);
        assert_eq!(attribution.decisions, Some(json!([])));
        assert_eq!(
            attribution.cut_attribution.as_deref(),
            Some(ITERATION_FLOOR_CUT)
        );
    }

    /// A loop that never reported must not read as a loop with nothing to
    /// report: no decisions, no attribution, and a source that says so.
    #[test]
    fn an_unreported_budget_yields_no_decisions_and_no_attribution() {
        let attribution = attribution_from_run_record(Some(&json!({"metadata": {}})), true);
        assert_eq!(attribution.decisions, None);
        assert_eq!(attribution.cut_attribution, None);
        assert_eq!(attribution.source(), DecisionsSource::RecordWithoutBudget);
        assert_eq!(attribution.source().as_str(), "record_without_budget");
    }

    #[test]
    fn a_missing_run_record_yields_no_attribution() {
        let attribution = attribution_from_run_record(None, true);
        assert_eq!(attribution.decisions, None);
        assert_eq!(attribution.source(), DecisionsSource::RecordMissing);
    }

    /// THE FALSIFIER FOR THE SPLIT (bc#8768). Every production review reported
    /// `unavailable`, and the word was equally consistent with a silent loop
    /// and with a reader that never opened the file. The three causes must
    /// read differently or the next reader draws the wrong conclusion the same
    /// way, and they point at different owners.
    #[test]
    fn the_three_ways_to_have_no_decisions_are_told_apart() {
        let missing = attribution_from_record_load(RecordLoad::Missing, true);
        let unreadable = attribution_from_record_load(RecordLoad::Unreadable, true);
        let budget_without_decisions = json!({"metadata": {"adaptive_budget": {"initial": 22}}});
        let no_budget =
            attribution_from_record_load(RecordLoad::Loaded(&budget_without_decisions), true);

        let names = [
            missing.source().as_str(),
            unreadable.source().as_str(),
            no_budget.source().as_str(),
        ];
        assert_eq!(
            names,
            [
                "record_missing",
                "record_unreadable",
                "record_without_budget"
            ]
        );
        // Deduplicate before counting. `names` is a fixed-size array, so
        // asserting its own `len()` is a constant that holds however many of
        // the three wire names collide — which is the failure this exists to
        // catch.
        let mut distinct = names.to_vec();
        distinct.sort_unstable();
        distinct.dedup();
        assert_eq!(distinct.len(), names.len(), "{names:?}");
        for attribution in [&missing, &unreadable, &no_budget] {
            assert_eq!(attribution.decisions, None);
        }
        // And none of them is the reported case, which must stay reachable.
        let reported = attribution_from_run_record(Some(&record(0, 24, 24)), true);
        assert_eq!(reported.source(), DecisionsSource::HarnRunRecord);
    }
}
