# Blinded health-only checkpoint projection for staged-N gauntlet runs.
#
# The N=1 -> N=5 extension decision must be an execution-health check, never an
# outcome read (PRED-gauntlet §8). This filter is the ONLY sanctioned way to
# inspect trial JSONs at the N=1 checkpoint: it projects execution-health
# fields and structurally EXCLUDES every outcome-bearing field (verification
# enum, pass/fail, suspected_gamed, judge verdicts, checklist results, test
# output). `final_stop_reason` is reduced to a closed health-class enum so an
# outcome-flavored stop reason cannot leak through the raw string.
#
# Usage: jq -f scripts/gauntlet/health-checkpoint.jq eval-<cell>-*-t1.json
{
  cell: (.baseline_case_name // .case_name // "unknown"),
  timestamp: .timestamp,
  wall_time_seconds: .wall_time_seconds,
  concurrent_load_avg: .concurrent_load_avg,
  timed_out: (.timed_out // .agent_timed_out // false),
  verify_timed_out: (.verify_timed_out // false),
  stop_class: (
    (.final_stop_reason // "") as $r
    | if $r == "timeout" or ($r | test("timeout")) then "timeout"
      elif $r == "operator_cancelled" then "cancelled"
      elif $r == "judge_unavailable" then "judge_unavailable"
      elif ($r | test("process|spawn|exec|crash")) then "process_error"
      else "other"
      end
  ),
  arming: {
    active_flag_count: ((.active_flags // []) | length),
    fired_count: (.mechanism_liveness.fired_count // null),
    dormant_count: (.mechanism_liveness.dormant_count // null),
    inert_count: (.mechanism_liveness.inert_count // null),
    misconfigured_count: (.mechanism_liveness.misconfigured_count // null),
    degraded_count: (.mechanism_liveness.degraded_count // null),
    receipt_unobservable_count: (.mechanism_liveness.receipt_unobservable_count // null),
    any_inert: (.mechanism_liveness.any_inert // null)
  },
  cost_usd: .cost_usd,
  effective_timeout_seconds: .effective_timeout_seconds,
  hard_stop_count: (.agent_loop_hard_stop_count // null),
  recovery_receipt_count: (.agent_loop_recovery_receipt_count // null)
}
