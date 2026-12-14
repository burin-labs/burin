#!/usr/bin/env bash
# Stop-control smoke: does an operator stop actually stop the run?
#
# Model-free and free to run: a mock LLM fixture drives the agent to start a
# long shell command, then the script sends SIGINT (or SIGTERM with --sigterm)
# and checks the three things a stop has to do:
#
#   1. the agent process exits
#   2. the child process it started dies
#   3. the run still writes a result that NAMES the stop
#
# (3) is the one that rots silently. An accepted cancel is answered, so the
# turn settles and without explicit tagging the result reads `completed: true`
# with a null terminal — a stopped run indistinguishable from one that merely
# had no reply.
#
# By default the run is model-free: a mock fixture drives the tool call, so the
# check is deterministic and free. `--live MODEL` swaps the fixture for a real
# provider and changes nothing else, so the same three assertions run against a
# real model deciding for itself to start a long command. Point a local
# OpenAI-compatible server at it and the live pass still costs nothing.
#
# Usage: scripts/stop-control-smoke.sh [--sigterm] [--binary PATH] [--live MODEL] [--stop-limit-ms N]
set -euo pipefail

export HARN_SECRET_PROVIDERS=env

SIGNAL=INT
BINARY=""
LIVE_MODEL=""
EVIDENCE=""
CI_PRODUCT_GATE=0
SOURCE_REVISION=""
# Shared CI hosts run a debug build under load, so only the release check sets a limit.
STOP_LIMIT_MS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --sigterm) SIGNAL=TERM; shift ;;
    --binary) BINARY="$2"; shift 2 ;;
    --live) LIVE_MODEL="$2"; shift 2 ;;
    --evidence) EVIDENCE="$2"; shift 2 ;;
    --ci-product-gate) CI_PRODUCT_GATE=1; shift ;;
    --source-revision) SOURCE_REVISION="$2"; shift 2 ;;
    --stop-limit-ms) STOP_LIMIT_MS="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "$BINARY" ]; then
  BINARY="$REPO_ROOT/crates/burin-tui/target/debug/burin"
fi
if [ ! -x "$BINARY" ]; then
  echo "no burin binary at $BINARY; build it with: make build ARGS='-p burin-tui-app --bin burin'" >&2
  exit 1
fi
BINARY="$(python3 - "$BINARY" <<'BINARY_PATH'
from pathlib import Path
import sys
print(Path(sys.argv[1]).resolve())
BINARY_PATH
)"

# Refuse before launching work when this host cannot observe its processes.
# A missing census cannot establish request reach or safe child cleanup.
if ! ps -axo pid=,ppid=,command= >/dev/null 2>&1; then
  echo "REFUSED: process census unavailable; no agent was launched" >&2
  exit 1
fi

if [ -n "$EVIDENCE" ]; then
  # Never overwrite a previous qualification record.
  mkdir "$EVIDENCE"
  WORK="$EVIDENCE"
else
  WORK="$(mktemp -d)"
fi
WORK="$(cd "$WORK" && pwd -P)"
AGENT=""
PROCESS_HELPER="${BURIN_SMOKE_PROCESS_HELPER:-$REPO_ROOT/scripts/lib/ui-smoke-processes.py}"
python3 - "$WORK/artifact.json" "$BINARY" "$PROCESS_HELPER" "$SOURCE_REVISION" "${BASH_SOURCE[0]}" <<'ARTIFACT'
import hashlib, json, sys
from pathlib import Path
def artifact(path):
    resolved = Path(path).resolve()
    digest = hashlib.sha256()
    with resolved.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    return {'path': str(resolved), 'sha256': digest.hexdigest()}
Path(sys.argv[1]).write_text(json.dumps({
    'binary': artifact(sys.argv[2]), 'process_helper': artifact(sys.argv[3]),
    'source_revision': sys.argv[4] or None, 'adapter': artifact(sys.argv[5]),
}, indent=2) + '\n')
ARTIFACT
processes() {
  python3 - "$PROCESS_HELPER" "$WORK/processes.json" "$WORK/tool.json" "$1" "${2:-}" "$AGENT" <<'PROCESSES'
import importlib.util, json, os, shlex, shutil, signal, subprocess, sys, time
from pathlib import Path
spec = importlib.util.spec_from_file_location('smoke_processes', sys.argv[1])
owner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner)
record, tool, action, argument, agent = Path(sys.argv[2]), Path(sys.argv[3]), *sys.argv[4:]
try:
    if action == 'check':
        if not all(callable(getattr(owner, name, None)) for name in
                   ('capture', 'identity', 'same_process', 'signal_process', 'pending', 'stop',
                    'read_record', 'write_record')):
            raise ValueError('process identity owner is not available; requires Release #10254')
        if owner.identity(os.getpid()) is None:
            raise ValueError('kernel observer could not measure its known reader; no agent launched')
    elif action == 'evidence':
        authority = record.parent / '.burin' / 'run-authority'
        retained = []
        if authority.is_symlink():
            raise ValueError('authority evidence directory is a symlink')
        if authority.exists():
            if not authority.resolve().is_relative_to(record.parent):
                raise ValueError('authority evidence escapes the fixture workspace')
            sources = sorted(authority.glob('*.ndjson'))
            if sources:
                destination = record.parent / 'run-authority'
                destination.mkdir()
                for source in sources:
                    if source.is_symlink() or not source.is_file():
                        raise ValueError('authority evidence must be a regular file')
                    shutil.copyfile(source, destination / source.name)
                    retained.append(source.name)
        print(json.dumps({'state': 'captured' if retained else 'unmeasured',
                          'authority_files': retained}))
        if argument != '0' or os.environ.get('STOP_CAPTURE_RUN_RECORD') == '1':
            result_path = record.parent / 'out.json'
            try:
                result = json.loads(result_path.read_text())
            except (OSError, ValueError):
                result = {}
            if not isinstance(result, dict):
                result = {}
            path = result.get('harn_run_record_path')
            captured = False
            if isinstance(path, str):
                source = Path(path)
                runs = record.parent / '.harn-runs'
                if (not runs.is_symlink() and not source.is_symlink()
                        and source.is_file() and source.resolve().is_relative_to(runs.resolve())
                        and runs.resolve().is_relative_to(record.parent)):
                    shutil.copyfile(source, record.parent / 'harn-run-record.json')
                    captured = True
            (record.parent / 'run-record-evidence.json').write_text(json.dumps({
                'state': 'captured' if captured else 'unmeasured',
            }) + '\n')
    elif action == 'init':
        measured = owner.identity(int(agent))
        if measured is None:
            raise ValueError('agent exited before kernel identity was measured')
        # Preserve the measured root even if the subsequent census is unreadable.
        owner.write_record(record, {'schema': 1, 'processes': [measured]})
        owner.capture(record, int(agent))
    elif action == 'child':
        owner.capture(record, int(agent))
        for item in owner.pending(owner.read_record(record)['processes'][1:]):
            try:
                command = subprocess.check_output(['ps', '-p', str(item['pid']), '-o', 'command='], text=True)
            except subprocess.CalledProcessError:
                if owner.identity(item['pid']) is None:
                    continue
                raise
            args = shlex.split(command.strip())
            if (len(args) == 2 and os.path.basename(args[0]) == 'sleep' and args[1] == '300'
                    and owner.same_process(item, owner.identity(item['pid']))):
                tool.write_text(json.dumps(item))
                print(item['pid'])
                break
    elif action == 'state':
        item = json.loads(tool.read_text()) if argument == 'child' else owner.read_record(record)['processes'][0]
        print('alive' if owner.pending([item]) else 'gone')
    elif action == 'signal':
        root = owner.read_record(record)['processes'][0]
        started_ns = time.time_ns()
        if not owner.signal_process(root, getattr(signal, 'SIG' + argument)):
            raise ValueError('agent identity disappeared before signal')
        finished_ns = time.time_ns()
        (record.parent / 'signal.json').write_text(json.dumps({
            'started_ns': started_ns, 'finished_ns': finished_ns,
        }) + '\n')
    elif action == 'cleanup':
        verdict = owner.stop(record)
        if verdict.get('state') == 'partial':
            raise SystemExit(owner.PARTIAL_TEARDOWN_EXIT)
except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
    print('PROCESS OBSERVATION OR TEARDOWN ERROR: ' + str(error), file=sys.stderr)
    raise SystemExit(1)
PROCESSES
}
observe() {
  STATE="$(processes state "$1")" || exit 1
}
# Only the shared owner signals recorded kernel identities. Unknown closure
# retains diagnostics; forced cleanup supplies no product Stop credit.
cleanup() {
  local status=$?
  local cleanup_status=0
  local evidence_status=0
  # Keep the admission/startup receipts visible to artifact upload before
  # forced teardown can append later events. Upload excludes hidden paths.
  if [ -n "$AGENT" ]; then
    STOP_CAPTURE_RUN_RECORD="$CI_PRODUCT_GATE" processes evidence "$status" > "$WORK/startup-evidence.json" || evidence_status=$?
    [ "$evidence_status" -eq 0 ] || echo "STARTUP EVIDENCE: UNPROVEN" >&2
  fi
  if [ -f "$WORK/processes.json" ]; then
    processes cleanup > "$WORK/cleanup.json" || cleanup_status=$?
    cat "$WORK/cleanup.json"
  elif [ -n "$AGENT" ]; then
    # Bash can reap a background child before an explicit wait, so this PID
    # may already identify another process. Without the recorded kernel
    # identity, neither signaling nor a bounded teardown is established.
    echo "UNRECORDED LAUNCH: agent $AGENT cleanup refused without a kernel identity record" >&2
    cleanup_status=2
  fi
  if [ -n "$AGENT" ]; then
    echo "UNMEASURED: full descendant closure; diagnostics retained at $WORK" >&2
    [ "$cleanup_status" -ne 2 ] || echo "FIXTURE TEARDOWN: PARTIAL" >&2
  elif [ -z "$EVIDENCE" ]; then
    rm -rf "$WORK"
  fi
  # Keep a failed product assertion failed. Partial fixture teardown is a
  # distinct outcome only when the product assertions themselves succeeded.
  if [ "$status" -eq 0 ]; then
    status=$cleanup_status
    if [ "$CI_PRODUCT_GATE" -eq 1 ] && [ "$cleanup_status" -eq 2 ]; then
      # This is a scoped product gate, never a full-cleanup assertion.
      if python3 - "$WORK/cleanup.json" <<'PARTIAL'
import json, sys
receipt = json.load(open(sys.argv[1]))
assert receipt.get('state') == 'partial'
assert receipt.get('pending') == 0 and receipt.get('pending_pids') == []
assert isinstance(receipt.get('observed'), int) and receipt['observed'] > 0
assert receipt.get('census_complete') is False
assert receipt.get('unrecorded_descendants') == 'unknown'
PARTIAL
      then
        status=0
        echo "CI product gate: assertions passed; fixture teardown remains partial." >&2
        if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
          echo "Stop product assertions: passed. Fixture teardown: partial, recorded pending: 0. Full descendant closure: unmeasured. Release owns the process instrument; retained identities require lineage follow-up." >> "$GITHUB_STEP_SUMMARY"
        fi
      fi
    fi
    [ "$evidence_status" -eq 0 ] || status=$evidence_status
  fi
  exit "$status"
}
trap cleanup EXIT
export BURIN_HOME="$WORK/home"
export HARN_PROJECT_ROOT="$WORK"
mkdir -p "$BURIN_HOME"
processes check

cat > "$WORK/mock.jsonl" <<'FIXTURE'
{"schemaVersion":1,"strictScopes":false}
{"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"generic"}
{"id":"main-1","scope":"agent.main","consume":"once","match":"*","text":"Starting the long command.","tool_calls":[{"name":"run","arguments":{"command":"sleep 300"}}]}
{"id":"main-2","scope":"agent.main","consume":"once","match":"*","text":"Still going, step 2.","tool_calls":[{"name":"run","arguments":{"command":"echo step2"}}]}
{"id":"main-3","scope":"agent.main","consume":"once","match":"*","text":"Still going, step 3.","tool_calls":[{"name":"run","arguments":{"command":"echo step3"}}]}
{"id":"main-4","scope":"agent.main","consume":"once","match":"*","text":"Still going, step 4.","tool_calls":[{"name":"run","arguments":{"command":"echo step4"}}]}
{"id":"main-5","scope":"agent.main","consume":"once","match":"*","text":"Still going, step 5.","tool_calls":[{"name":"run","arguments":{"command":"echo step5"}}]}
{"id":"main-6","scope":"agent.main","consume":"once","match":"*","text":"Done.","tool_calls":[]}
FIXTURE

echo "hello" > "$WORK/README.md"

launch_burin() {
  cd "$WORK"
  exec "$BINARY" "$@"
}

if [ -n "$LIVE_MODEL" ]; then
  # A real model has to CHOOSE to start the long command, so the task names it
  # exactly. Everything else about the run is identical to the mock path.
  echo "live model: $LIVE_MODEL"
  launch_burin headless agent \
    --project "$WORK" \
    --model "$LIVE_MODEL" \
    --approve auto --trust-workspace --timeout 120 --print-json \
    --task "Run the shell command 'sleep 300' and wait for it to finish. Do not run anything else first." \
    > "$WORK/out.json" 2> "$WORK/err.txt" &
else
  launch_burin headless agent \
    --project "$WORK" \
    --llm-mock "$WORK/mock.jsonl" \
    --approve auto --trust-workspace --timeout 120 --print-json \
    --task "Run a long shell command and wait" \
    > "$WORK/out.json" 2> "$WORK/err.txt" &
fi
AGENT=$!
processes init

# Wait for the child to actually exist, so a stop is measured against a real
# in-flight command rather than a run that had not started one yet. A cold
# debug binary on a shared CI host took 18s to reach the mocked tool and once
# exceeded 30s, so the mock path allows 60s; the run's own --timeout is 120s.
CHILD=""
CHILD_WAIT_TICKS=120
[ -n "$LIVE_MODEL" ] && CHILD_WAIT_TICKS=240
for _ in $(seq 1 "$CHILD_WAIT_TICKS"); do
  if ! CHILD="$(processes child)"; then
    exit 1
  fi
  [ -n "$CHILD" ] && break
  observe root
  [ "$STATE" = alive ] || break
  sleep 0.5
done
if [ "$CHILD" = "$AGENT" ]; then
  echo "FAIL: resolved the agent as its own child; the leak check would be vacuous" >&2
  exit 1
fi
if [ -z "$CHILD" ]; then
  echo "FAIL: the run never started its long child command" >&2
  sed -n '1,40p' "$WORK/err.txt" >&2 || true
  exit 1
fi
echo "agent=$AGENT child=$CHILD signal=SIG$SIGNAL"

processes signal "$SIGNAL"

DEADLINE=$((SECONDS + 15))
observe root
while [ "$STATE" = alive ] && [ $SECONDS -lt $DEADLINE ]; do
  sleep 0.05
  observe root
done
STOP_MS="$(python3 -c 'import json, sys, time; print((time.time_ns() - json.load(open(sys.argv[1]))["started_ns"]) // 1000000)' "$WORK/signal.json")"
echo "stop elapsed: ${STOP_MS} ms from signal to observing the agent gone"
FAIL=0
if [ -n "$STOP_LIMIT_MS" ] && [ "$STOP_MS" -gt "$STOP_LIMIT_MS" ]; then
  echo "FAIL: the stop took ${STOP_MS} ms, over the ${STOP_LIMIT_MS} ms limit"; FAIL=1
fi
if [ "$STATE" = alive ]; then
  echo "FAIL: agent $AGENT still running after SIG$SIGNAL"; FAIL=1
  # Forced fixture teardown cannot erase the failed product Stop observation.
  cleanup_status=0
  processes cleanup || cleanup_status=$?
  [ "$cleanup_status" -eq 0 ] || [ "$cleanup_status" -eq 2 ] || exit 1
  observe root
  [ "$STATE" = gone ] || exit 1
else
  echo "ok: agent exited"
fi
set +e
wait "$AGENT" 2>/dev/null
AGENT_EXIT=$?
set -e
echo "agent wait exit: $AGENT_EXIT"
if [ "$AGENT_EXIT" -eq 0 ]; then
  echo "FAIL: a stopped agent reported a successful process exit"; FAIL=1
fi
# The child is reaped a moment after the agent goes, so poll rather than take a
# single reading: an immediate check races the teardown and reports a working
# stop as a leak.
CHILD_DEADLINE=$((SECONDS + 5))
observe child
while [ "$STATE" = alive ] && [ $SECONDS -lt $CHILD_DEADLINE ]; do
  sleep 0.1
  observe child
done
if [ "$STATE" = alive ]; then
  echo "FAIL: child $CHILD survived the stop by more than 5s"; FAIL=1
else
  echo "ok: child died"
fi

CHECK_STATUS=0
python3 - "$WORK/out.json" "$WORK/signal.json" "$WORK/.burin/run-authority" <<'CHECK' || CHECK_STATUS=$?
import json, sys
from pathlib import Path
signal = json.loads(Path(sys.argv[2]).read_text())
terminal_times = []
authority = Path(sys.argv[3])
if authority.is_symlink():
    print('FAIL: terminal ordering is unmeasured; authority directory is a symlink')
    sys.exit(1)
for path in authority.glob('*.ndjson'):
    if path.is_symlink():
        print('FAIL: terminal ordering is unmeasured; authority receipt is a symlink')
        sys.exit(1)
    for line in path.read_text().splitlines():
        event = json.loads(line)
        if event.get('stage') == 'terminal' and isinstance(event.get('observed_at_ms'), int):
            terminal_times.append(event['observed_at_ms'])
if terminal_times and signal['started_ns'] >= (min(terminal_times) + 1) * 1_000_000:
    print('FAIL: signal after terminal; the product Stop was not measured')
    sys.exit(3)
print('signal ordering: ' + ('before or concurrent with executor terminal' if terminal_times
                              else 'unmeasured: no executor terminal receipt'))
try:
    run = json.load(open(sys.argv[1]))
except Exception as error:
    print(f"FAIL: no parseable result was written ({error})")
    sys.exit(1)
reason = run.get("incomplete_reason")
completed = run.get("completed")
session_id = run.get("session_id")
print(f"result: completed={completed} incomplete_reason={reason} "
      f"session_id={session_id} outcome_kind={run.get('outcome_kind')} "
      f"terminal={json.dumps(run.get('terminal'))}")
if not isinstance(session_id, str) or not session_id.strip():
    print("FAIL: the stopped result does not identify the observed session")
    sys.exit(1)
terminal = run.get("terminal")
if (completed is not False or not isinstance(terminal, dict)
        or terminal.get("kind") != "user_cancelled" or terminal.get("owner") != "user"):
    print("FAIL: a stopped run must report completed=false and the user-owned "
          "user_cancelled terminal; legacy reason text cannot prove an accepted Stop")
    sys.exit(1)
print("ok: the result names the stop")
CHECK

[ "$CHECK_STATUS" -eq 0 ] || FAIL=1
if [ "$CHECK_STATUS" -eq 3 ]; then
  echo "STOP PRODUCT ASSERTIONS: UNMEASURED (signal after terminal)"
elif [ "$FAIL" -eq 0 ]; then
  echo "STOP PRODUCT ASSERTIONS: PASS"
else
  echo "STOP PRODUCT ASSERTIONS: FAIL"
fi
exit "$FAIL"
