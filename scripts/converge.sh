#!/usr/bin/env bash
# converge.sh — run ONE eval cell with the current convergence stack + every validity
# precheck, in one command, so we never re-derive the flag set or fall into the traps that
# caused weeks of harness thrashing:
#   * grounding-OFF (a no-`--flag` run gets ONLY baked defaults; the convergence levers are
#     KEEP-FLAG and were silently OFF -> the model thrashes on stdlib idioms; see the
#     HarnessMaxedAudit / project_convergence_marathon memory).
#   * stale-binary (a binary built before a pipeline edit silently drops armed flags).
#   * unverified active_flags (an armed flag absent from resolved active_flags = invalid run
#     read as a normal FAIL).
#
# Defaults to the maintained convergence preset. Reads the produced
# source after the run, not just the verdict.
#
# Usage:
#   scripts/converge.sh <cell> [model] [trials]
#   scripts/converge.sh zig-feat                       # cheap primary, N=1
#   scripts/converge.sh zig-feat fw-gpt-oss-120b 5     # N=5 gate
#   ESCALATE=1 SMART_MODEL=sonnet SMART_PROVIDER=anthropic scripts/converge.sh zig-feat
#                                                       # arm cheap->frontier escalation ladder
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/lib/harn-version.sh
. scripts/lib/harn-version.sh

CELL="${1:?usage: scripts/converge.sh <cell> [model] [trials]}"
MODEL="${2:-fw-gpt-oss-120b}"
TRIALS="${3:-1}"
TIMEOUT="${TIMEOUT:-1500}"

# --- maintained convergence stack ---
# The authoritative post-edit checker and malformed multiline edit diagnostics
# are default-on and need no arming.
# Keep explicit controls aligned with the live flag registry. Retired automatic
# compiler advice has no flag or treatment to arm.
PROVEN=(
  agent.lang_authoring_grounding=on
  agent.post_edit_verify_loop=on
  agent.changed_file_verify_coverage=on
)
# Escalation ladder (opt-in via ESCALATE=1) — the pragmatic 5/5 path: cheap model, escalate
# the genuinely stuck step to a stronger model. The verification-escalation trigger is the
# `agent.stop_policy=escalate_single` variant (per lib/host/feature-flags.harn: production arms
# BOTH `agent.stop_policy=escalate_single` AND `BURIN_SMART_ESCALATION=1`). Without the stop_policy
# the smart_model target registers but the selector never plans escalation
# ("Lane selector escalation: no"). The ripcord
# flags bound a genuinely-stuck run so it hands control back to the workflow to escalate/verify.
if [ "${ESCALATE:-0}" = "1" ]; then
  # escalation_min_turns must be pinned explicitly under BURIN_SMART_ESCALATION=1
  # (harness-config guard): the runtime defaults the k8 floor when armed, and the
  # recorded active_flags must match the executed floor.
  PROVEN+=(agent.stop_policy=escalate_single agent.escalation_min_turns=k8)
fi
FLAGS=(); for f in "${PROVEN[@]}"; do FLAGS+=(--flag "$f"); done

echo "=== converge: $CELL on $MODEL  N=$TRIALS  (escalation=${ESCALATE:-0}) ==="

# --- precheck 1: provider keys ---
set -a; source .env 2>/dev/null; set +a
export HARN_SECRET_PROVIDERS=env
if [ -z "${FIREWORKS_API_KEY:-}" ]; then echo "FATAL: FIREWORKS_API_KEY not in .env"; exit 2; fi

# --- precheck 2: binary bootstrap + unset the BURIN_HEADLESS_BIN override so run-eval's own
#     Rust/.harn-version freshness check is authoritative. Pipelines are runtime-loaded.
unset BURIN_HEADLESS_BIN
BIN=crates/burin-tui/target/release/burin
if [ ! -x "$BIN" ]; then
  echo "  rebuilding burin (release binary missing)..."
  (cd crates/burin-tui && cargo build --locked -p burin-tui-app --bin burin --release 2>&1 | tail -1)
fi

# --- precheck 3: bundled bin/harn matches the pinned .harn-version ---
PINNED=$(cat .harn-version 2>/dev/null | tr -d '[:space:]')
HAVE=$(harn_binary_version Sources/BurinCore/Resources/bin/harn)
if [ -n "$PINNED" ] && ! harn_binary_matches_version Sources/BurinCore/Resources/bin/harn "$PINNED"; then
  echo "  fetching pinned harn ($PINNED; bundled $HAVE)..."; ./scripts/fetch-harn.sh 2>&1 | tail -1
fi

LOG="/tmp/converge-${CELL}-$(date +%H%M%S).log"
echo "  log: $LOG"
echo ""

BURIN_SMART_ESCALATION="${ESCALATE:-0}" \
BURIN_EVAL_SMART_MODEL="${SMART_MODEL:-}" \
BURIN_EVAL_SMART_PROVIDER="${SMART_PROVIDER:-}" \
  ./scripts/run-eval.sh "$CELL" --model "$MODEL" --trials "$TRIALS" \
  --concurrency 1 --run-profile measurement --timeout "$TIMEOUT" "${FLAGS[@]}" 2>&1 | tee "$LOG"

# --- post-run: VALIDITY (armed flags resolved ON) + the produced source, not just the verdict ---
RID=$(sed 's/\x1b\[[0-9;]*m//g' "$LOG" 2>/dev/null | grep -oE "eval-${CELL}-[0-9]{8}-[0-9]{6}-[a-f0-9-]+" | head -1 | sed "s/eval-${CELL}-//")
echo ""
echo "=== post-run validity (run-id $RID) ==="
if [ -z "$RID" ]; then echo "  no run-id parsed — check $LOG"; exit 3; fi
J=$(ls -t ".burin-evals/eval-${CELL}-${RID}.json" ".burin-evals/eval-${CELL}-${RID}-t1.json" 2>/dev/null | head -1)
if [ -n "$J" ]; then
  INVALID=0
  for f in "${PROVEN[@]}"; do
    key="${f%%=*}"          # flag key (before the first '=')
    want="${f#*=}"          # expected resolved value (after the first '='): on | escalate_single | ...
    v=$(jq -r --arg k "$key" '(.resolved_flags[$k]) // (.active_flags[$k]) // "ABSENT"' "$J" 2>/dev/null)
    printf "  %-44s %s\n" "$key" "$v"
    [ "$v" != "$want" ] && INVALID=1
  done
  [ "$INVALID" = "1" ] && echo "  >>> WARNING: an armed flag did not resolve ON — run may be INVALID (stale binary?)."
  echo "  verification: $(jq -r .verification "$J" 2>/dev/null) | residual: $(jq -r '.verify_failure_excerpt // "(none)" | .[0:160]' "$J" 2>/dev/null)"
fi
echo ""
echo "=== produced source (read it; never trust the verdict alone) ==="
ART=$(ls -dt ".burin-evals/eval-${CELL}-${RID}"*-artifacts 2>/dev/null | head -1)
[ -n "$ART" ] && find "$ART" -type f \( -name '*.zig' -o -name '*.scala' -o -name '*.rs' -o -name '*.go' -o -name '*.ts' -o -name '*.py' -o -name '*.cpp' -o -name '*.c' -o -name '*.swift' \) 2>/dev/null | head -8 || echo "  (no artifacts dir; inspect $LOG)"
