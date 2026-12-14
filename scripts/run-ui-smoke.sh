#!/bin/bash
# Real-app UI smoke: launch the bundled Burin IDE against a generated Git
# workspace whose `git ls-files -z` output exceeds pipe capacity, submit a
# prompt through the composer with a deterministic mock provider, and assert
# durable turn progress + main-actor liveness.
#
# Streaming assertions are two properties: presentation coalescing against a
# Swift-side synthetic burst, and fixture-owned reply text arriving via a
# signal the harness does not mint. BURIN_UI_TEST_REPLY_MARKER is a harness
# label only; it must differ from the fixture reply body.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${ROOT_DIR}/Burin Code.app"
APP_EXECUTABLE="${APP_BUNDLE}/Contents/MacOS/burin"
FIXTURE_PATH="${ROOT_DIR}/scripts/fixtures/ui-smoke-prompt-reply.jsonl"
PROMPT_TEXT="${BURIN_UI_SMOKE_PROMPT:-Reply with the smoke marker and stop.}"
REPLY_MARKER="${BURIN_UI_SMOKE_REPLY_MARKER:-UI_SMOKE_PROMPT_REPLY}"
# Match the dogfood workspace scale while long names guarantee that
# null-delimited `git ls-files` also exceeds a 64 KiB pipe.
LARGE_FILE_COUNT="${BURIN_UI_SMOKE_FILE_COUNT:-4050}"
STREAM_CHUNK_COUNT="${BURIN_UI_SMOKE_STREAM_CHUNK_COUNT:-4000}"
ARTIFACT_DIR="${BURIN_UI_SMOKE_ARTIFACT_DIR:-}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/burin-ui-smoke.XXXXXX")"
PROJECT_PATH="${TMP_DIR}/project"
RETENTION_HOME="${TMP_DIR}/burin-home"
FILE_PATH="${PROJECT_PATH}/README.md"
STATE_PATH="${TMP_DIR}/native-core.json"
LOG_PATH="${TMP_DIR}/native-core.log"
# Named so the failing step can point at the file the artifact will contain.
BUILD_LOG_NAME="build-app-bundle.log"
BUILD_LOG_PATH="${TMP_DIR}/${BUILD_LOG_NAME}"
# Enough to carry a Swift error and the lines that led to it, without pasting a
# whole build into the run log.
BUILD_LOG_TAIL_LINES="${BURIN_UI_SMOKE_BUILD_LOG_TAIL:-200}"
FAILED=0
APP_TREE_CENSUS_FAILED=0

# Descendants may reparent after an app crash. Retain observed kernel identities
# while it runs; cleanup verifies their exit without retaining command arguments.
record_app_process_tree() {
  exec python3 "${ROOT_DIR}/scripts/lib/ui-smoke-processes.py" record "${APP_TREE_RECORD}" --pid "${APP_PID}"
}

stop_app_process_tree() {
  local cleanup_failed="${APP_TREE_CENSUS_FAILED}"
  [[ -n "${APP_PID:-}" ]] || return "${cleanup_failed}"
  local recorder_failed=0
  if [[ -n "${APP_TREE_RECORDER_PID:-}" ]]; then
    if kill -0 "${APP_TREE_RECORDER_PID}" 2>/dev/null; then
      kill "${APP_TREE_RECORDER_PID}" 2>/dev/null || true
      wait "${APP_TREE_RECORDER_PID}" 2>/dev/null || true
    else
      wait "${APP_TREE_RECORDER_PID}" || recorder_failed=1
    fi
    APP_TREE_RECORDER_PID=""
  fi
  local teardown_status=0
  python3 "${ROOT_DIR}/scripts/lib/ui-smoke-processes.py" stop "${APP_TREE_RECORD}" || teardown_status=$?
  [[ "${teardown_status}" -eq 2 ]] || cleanup_failed=1
  if [[ "${cleanup_failed}" -ne 0 ]]; then
    # A missing census cannot prove descendant exit. Still stop our own active
    # shell child; do not signal an unowned PID from a failed or stale record.
    local app_job
    for app_job in $(jobs -pr; jobs -ps); do
      if [[ "${app_job}" == "${APP_PID}" ]]; then
        kill -KILL "${APP_PID}" 2>/dev/null || true
      fi
    done
  fi
  wait "${APP_PID}" 2>/dev/null || true
  APP_PID=""
  if [[ "${recorder_failed}" -ne 0 ]]; then
    cleanup_failed=1
    echo "Smoke process recorder failed; descendant census is incomplete." >&2
  fi
  APP_TREE_CENSUS_FAILED="${cleanup_failed}"
  [[ "${cleanup_failed}" -eq 0 ]] || return 1
  return 2
}

cleanup() {
  # The script's own exit status, captured before anything here overwrites it.
  # `FAILED` is only set by the assertions further down, so a `set -e` abort —
  # a failing build, most of all — would otherwise look like a pass to the
  # block below and retain nothing.
  local status=$?
  local cleanup_failed=0

  local teardown_status=0
  stop_app_process_tree || teardown_status=$?
  if [[ "${teardown_status}" -ne 0 && "${teardown_status}" -ne 2 ]]; then
    cleanup_failed=1
    status=1
  fi

  if [[ ( "${FAILED}" -ne 0 || "${status}" -ne 0 ) && -n "${ARTIFACT_DIR}" ]]; then
    mkdir -p "${ARTIFACT_DIR}"
    cp -R "${TMP_DIR}/." "${ARTIFACT_DIR}/" 2>/dev/null || true
    if [[ -d "${PROJECT_PATH}/.burin" ]]; then
      mkdir -p "${ARTIFACT_DIR}/project-burin"
      cp -R "${PROJECT_PATH}/.burin/." "${ARTIFACT_DIR}/project-burin/" 2>/dev/null || true
    fi
    # The upload skips hidden paths; the session store holds each tool result.
    if [[ -d "${PROJECT_PATH}/.harn" ]]; then
      mkdir -p "${ARTIFACT_DIR}/project-harn"
      cp "${PROJECT_PATH}"/.harn/session-store.sqlite* "${ARTIFACT_DIR}/project-harn/" 2>/dev/null || true
    fi
    echo "Retained UI smoke diagnostics under ${ARTIFACT_DIR}" >&2
  fi

  if [[ "${cleanup_failed}" -ne 0 ]]; then
    echo "Retaining ${TMP_DIR}: smoke process cleanup is unproven." >&2
    exit 1
  fi

  if [[ -n "${APP_TREE_RECORD:-}" && -f "${APP_TREE_RECORD}" ]]; then
    echo "Recorded app identities stopped; complete descendant closure is unproven. Retaining ${TMP_DIR}." >&2
    return
  fi

  # The Harn child may finish a final atomic cache rename just after the app
  # process exits. Retry this exact temporary path rather than failing a passed
  # smoke on macOS's transient "Directory not empty" result.
  for _ in 1 2 3; do
    if rm -rf "${TMP_DIR}" 2>/dev/null; then
      return
    fi
    sleep 0.2
  done
  echo "Could not remove temporary UI smoke directory ${TMP_DIR}" >&2
}
trap cleanup EXIT

if [[ ! -f "${FIXTURE_PATH}" ]]; then
  echo "Missing mock fixture at ${FIXTURE_PATH}" >&2
  exit 1
fi

echo "Building app bundle..."
# Both streams into the temporary directory, which the cleanup trap copies to
# the artifact directory on any failure. Discarding stdout here left a failed
# build to be diagnosed from whatever it happened to write to stderr, which for
# a week of scheduled runs was two warnings and no error at all (#9139).
if ! "${ROOT_DIR}/build-app-bundle.sh" >"${BUILD_LOG_PATH}" 2>&1; then
  echo "Building the app bundle failed. Last ${BUILD_LOG_TAIL_LINES} lines of ${BUILD_LOG_NAME}:" >&2
  tail -n "${BUILD_LOG_TAIL_LINES}" "${BUILD_LOG_PATH}" >&2 || true
  exit 1
fi

if [[ ! -x "${APP_EXECUTABLE}" ]]; then
  echo "App executable missing at ${APP_EXECUTABLE}" >&2
  exit 1
fi

echo "Generating large Git workspace (${LARGE_FILE_COUNT} tracked files, ${STREAM_CHUNK_COUNT} synthetic burst chunks)..."
python3 - "${PROJECT_PATH}" "${LARGE_FILE_COUNT}" "${FIXTURE_PATH}" <<'PY'
import json
import os
import pathlib
import shutil
import subprocess
import sys

project = pathlib.Path(sys.argv[1])
count = int(sys.argv[2])
fixture_src = pathlib.Path(sys.argv[3])

if project.exists():
    shutil.rmtree(project)
project.mkdir(parents=True)

readme = project / "README.md"
readme.write_text("# UI smoke project\n\nDeterministic prompt smoke workspace.\n", encoding="utf-8")

generated = project / "Sources" / "Generated"
generated.mkdir(parents=True)
# Inflate each path so fewer files still exceed the 64 KiB pipe capacity.
path_pad = "LongGeneratedPathToExceedPipeCapacity" * 2
for index in range(count):
    path = generated / f"{path_pad}_{index:05d}.swift"
    declarations = "".join(
        f"struct Generated{index}_{symbol} {{ let value = {symbol} }}\n"
        for symbol in range(8)
    )
    path.write_text(declarations, encoding="utf-8")

burin = project / ".burin"
burin.mkdir(parents=True)
fixture_dst = burin / "ui-smoke-prompt-reply.jsonl"
# Copy the fixture unchanged so reply text stays fixture-owned. The synthetic
# presentation burst is generated in Swift, not rewritten into this file.
shutil.copyfile(fixture_src, fixture_dst)
records = [json.loads(line) for line in fixture_src.read_text(encoding="utf-8").splitlines() if line]
empty_records = [dict(record) for record in records]
for record in empty_records:
    if record.get("id") != "reply":
        continue
    record["text"] = "<done>##DONE##</done>"
    record["stream_chunks"] = [record["text"]]
(burin / "ui-smoke-prompt-empty.jsonl").write_text(
    "\n".join(json.dumps(record, separators=(",", ":")) for record in empty_records) + "\n",
    encoding="utf-8",
)
# The main agent's call fails at the provider, the way a dead network or an
# open circuit breaker does. The turn must still say why in the panel.
fail_records = [dict(record) for record in records]
for record in fail_records:
    if record.get("id") != "reply":
        continue
    record.pop("text", None)
    record.pop("stream_chunks", None)
    record["error"] = {"category": "auth", "message": "UI smoke injected provider failure"}
(burin / "ui-smoke-prompt-fail.jsonl").write_text(
    "\n".join(json.dumps(record, separators=(",", ":")) for record in fail_records) + "\n",
    encoding="utf-8",
)
# Consent modes: the main agent asks for one risky git command per call
# (bc#9634), then finishes.
consent_records = []
for record in records:
    if record.get("id") == "reply":
        continue
    if record.get("id") == "task-intent":
        intent = json.loads(record["text"])
        intent.update(
            deliverable="workspace_change",
            requires_workspace_write=True,
            should_use_read_only_agent=False,
        )
        record = dict(record, text=json.dumps(intent))
    consent_records.append(record)
consent = json.loads((fixture_src.parent / "ui-smoke-consent-commands.json").read_text())
for index, command in enumerate(consent["approvable"] + consent["floor"]):
    consent_records.append({
        "id": f"consent-{index}", "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [{"name": "run", "arguments": {"command": command}}],
    })
consent_records.append({
    "id": "reply", "scope": "agent.main", "consume": "sticky", "match": "*",
    "text": "<done>##DONE##</done>",
})
(burin / "ui-smoke-consent.jsonl").write_text(
    "\n".join(json.dumps(record, separators=(",", ":")) for record in consent_records) + "\n",
    encoding="utf-8",
)
(burin / "testbench-settings.json").write_text(
    json.dumps(
        {
            "mode": "mock",
            "mockFixturePath": str(fixture_dst),
            "replayTapePath": "",
        },
        indent=2,
        sort_keys=True,
    )
    + "\n",
    encoding="utf-8",
)

subprocess.run(["git", "init"], cwd=project, check=True, stdout=subprocess.DEVNULL)
subprocess.run(
    ["git", "-c", "user.name=Burin UI Smoke", "-c", "user.email=ui-smoke@burin.local", "add", "."],
    cwd=project,
    check=True,
    stdout=subprocess.DEVNULL,
)
subprocess.run(
    [
        "git",
        "-c",
        "user.name=Burin UI Smoke",
        "-c",
        "user.email=ui-smoke@burin.local",
        "commit",
        "-m",
        "UI smoke fixture workspace",
    ],
    cwd=project,
    check=True,
    stdout=subprocess.DEVNULL,
)

listed = subprocess.check_output(
    ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    cwd=project,
)
byte_count = len(listed)
if byte_count <= 64 * 1024:
    raise SystemExit(
        f"generated workspace git ls-files -z output is only {byte_count} bytes; need >65536"
    )
print(f"workspace ready at {project} ({byte_count} ls-files bytes)")
PY

LS_FILES_BYTES="$(git -C "${PROJECT_PATH}" ls-files -z --cached --others --exclude-standard | wc -c | tr -d ' ')"
echo "Verified git ls-files -z size: ${LS_FILES_BYTES} bytes"
if [[ "${LS_FILES_BYTES}" -le 65536 ]]; then
  echo "Generated workspace is too small to exercise pipe-capacity checkpoint discovery" >&2
  FAILED=1
  exit 1
fi

# Seed the privacy path before the app opens the project. This is deliberately
# outside the automation state: only ChatHistoryService.configure can invoke
# the bundled Rust helper and produce the receipt.
mkdir -p "${RETENTION_HOME}" "${PROJECT_PATH}/.burin/tool-results"
printf '%s\n' '{"tui":{"history":{"retentionDays":1}}}' > "${RETENTION_HOME}/config.json"
printf '%s\n' old > "${PROJECT_PATH}/.burin/tool-results/retention-old.txt"
printf '%s\n' fresh > "${PROJECT_PATH}/.burin/tool-results/retention-fresh.txt"
touch -t 202001010000 "${PROJECT_PATH}/.burin/tool-results/retention-old.txt"

dump_failure_diagnostics() {
  if [[ -n "${APP_PID:-}" ]] && kill -0 "${APP_PID}" 2>/dev/null; then
    echo "Capturing a 5-second /usr/bin/sample from pid ${APP_PID}..." >&2
    /usr/bin/sample "${APP_PID}" 5 1 -file "${TMP_DIR}/burin-main-thread.sample.txt" >/dev/null 2>&1 || true
  fi
  echo "UI smoke failed; app log follows:" >&2
  sed -n '1,240p' "${LOG_PATH}" >&2 || true
  echo "Automation snapshot:" >&2
  if [[ -f "${STATE_PATH}" ]]; then
    cat "${STATE_PATH}" >&2 || true
  else
    echo "(missing)" >&2
  fi
  echo "Conversation logs:" >&2
  if [[ -d "${PROJECT_PATH}/.burin/logs" ]]; then
    find "${PROJECT_PATH}/.burin/logs" -type f -name '*.md' -print -exec sed -n '1,160p' {} \; >&2 || true
  else
    echo "(none)" >&2
  fi
  if [[ -n "${APP_PID:-}" ]]; then
    echo "Unified log for pid ${APP_PID}:" >&2
    # Burin does not log under one subsystem. `com.burin.code` carries most of
    # it, but readiness, the provider registry, and the persona catalog use
    # `com.burin.core` / `com.burin.app` / `BurinCore`, and the tool and
    # pipeline layers use `tools` / `harn-pipeline`. Filtering to two of them
    # discarded exactly the records a stalled turn needs (bc#6931), so match the
    # family and drop only SecretsManager, which emits hundreds of identical
    # "No .env file found" lines that would otherwise crowd out the tail.
    /usr/bin/log show --last 5m --info --debug \
      --predicate "processIdentifier == ${APP_PID} \
AND (subsystem BEGINSWITH 'com.burin' \
OR subsystem IN {'burincode', 'BurinCore', 'tools', 'harn-pipeline'}) \
AND category != 'SecretsManager'" 2>/dev/null \
      | tail -n 400 >&2 || true
  fi
}

run_smoke() {
  local mode="$1"
  local state_path="${TMP_DIR}/${mode}.json"
  local log_path="${TMP_DIR}/${mode}.log"
  local cancel_flag=0
  local fixture_name="ui-smoke-prompt-reply.jsonl"
  local reply_marker="${REPLY_MARKER}"
  local projected_chunk_count="${STREAM_CHUNK_COUNT}"
  if [[ "${mode}" == "prompt-cancel" ]]; then
    cancel_flag=1
  elif [[ "${mode}" == "prompt-empty" ]]; then
    fixture_name="ui-smoke-prompt-empty.jsonl"
    projected_chunk_count=0
  elif [[ "${mode}" == "prompt-fail" ]]; then
    fixture_name="ui-smoke-prompt-fail.jsonl"
    projected_chunk_count=0
  fi
  local approval_log="${TMP_DIR}/${mode}-approvals.jsonl"
  local extra_env=()
  local prompt_text="${PROMPT_TEXT}"
  if [[ "${mode}" == consent-* ]]; then
    # A reply-only prompt gets a read-only tool set, which never reaches a card.
    prompt_text="Delete the feature branch on origin, discard my local edits, and force-push main."
    fixture_name="ui-smoke-consent.jsonl"
    projected_chunk_count=0
    extra_env=(
      BURIN_UI_TEST_APPROVAL_DECISION="${mode#consent-}"
      BURIN_UI_TEST_APPROVAL_LOG="${approval_log}"
    )
  fi

  rm -f "${state_path}" "${log_path}" "${approval_log}"
  # Reset conversation residue between phases.
  rm -rf "${PROJECT_PATH}/.burin/logs"

  echo "Launching UI smoke mode=${mode}"
  # Launch the binary directly (not a subshell) so APP_PID tracks burin itself.
  #
  # `BURIN_SKIP_KEYCHAIN=1` belongs with the placeholder provider keys below:
  # together they say this run carries no real credentials and must not read or
  # write the login Keychain of whatever machine it lands on. Without it,
  # `HarnProviderCredentialBroker.references` tries to stage those placeholders
  # into Harn's native keyring; where no login Keychain is usable — every CI
  # runner, per `ci.yml`, which sets this same variable for exactly this reason
  # — staging fails, the broker drops the credentials, and the turn never
  # starts. That is what made this smoke depend on ambient Keychain state
  # instead of on the app.
  env \
    BURIN_UI_AUTOMATION=1 \
    BURIN_UI_TEST_PROJECT_PATH="${PROJECT_PATH}" \
    BURIN_UI_TEST_FILE_PATH="${FILE_PATH}" \
    BURIN_UI_TEST_STATE_PATH="${state_path}" \
    BURIN_UI_TEST_PROMPT="${prompt_text}" \
    BURIN_UI_TEST_MOCK_FIXTURE="${PROJECT_PATH}/.burin/${fixture_name}" \
    BURIN_UI_TEST_REPLY_MARKER="${reply_marker}" \
    BURIN_UI_TEST_STREAM_CHUNK_COUNT="${projected_chunk_count}" \
    BURIN_UI_TEST_CANCEL_AFTER_SUBMIT="${cancel_flag}" \
    BURIN_HOME="${RETENTION_HOME}" \
    BURIN_CACHE_DISABLE=1 \
    BURIN_SKIP_KEYCHAIN=1 \
    ANTHROPIC_API_KEY=burin-ui-smoke-placeholder \
    OPENAI_API_KEY=burin-ui-smoke-placeholder \
    OPENROUTER_API_KEY=burin-ui-smoke-placeholder \
    AI_GATEWAY_API_KEY=burin-ui-smoke-placeholder \
    HUGGINGFACE_API_KEY=burin-ui-smoke-placeholder \
    TOGETHER_AI_API_KEY=burin-ui-smoke-placeholder \
    DASHSCOPE_API_KEY=burin-ui-smoke-placeholder \
    FIREWORKS_API_KEY=burin-ui-smoke-placeholder \
    MOONSHOT_API_KEY=burin-ui-smoke-placeholder \
    DEEPINFRA_API_KEY=burin-ui-smoke-placeholder \
    SAMBANOVA_API_KEY=burin-ui-smoke-placeholder \
    GITHUB_TOKEN=burin-ui-smoke-placeholder \
    HARN_CLOUD_API_KEY=burin-ui-smoke-placeholder \
    ${extra_env[@]+"${extra_env[@]}"} \
    "${APP_EXECUTABLE}" >"${log_path}" 2>&1 &
  APP_PID=$!
  APP_TREE_RECORD="${TMP_DIR}/app-process-tree-${mode}.json"
  python3 "${ROOT_DIR}/scripts/lib/ui-smoke-processes.py" init "${APP_TREE_RECORD}" --pid "${APP_PID}"
  record_app_process_tree &
  APP_TREE_RECORDER_PID=$!
  STATE_PATH="${state_path}"
  LOG_PATH="${log_path}"

  if ! python3 - "${state_path}" "${PROJECT_PATH}" "${FILE_PATH}" "${APP_PID}" "${reply_marker}" "${mode}" "${prompt_text}" "${STREAM_CHUNK_COUNT}" "${FIXTURE_PATH}" "${approval_log}" <<'PY'
import json
import os
import pathlib
import sys
import time

state_path = pathlib.Path(sys.argv[1])
expected_root = os.path.realpath(sys.argv[2])
expected_file = os.path.realpath(sys.argv[3])
app_pid = int(sys.argv[4])
reply_marker = sys.argv[5]
mode = sys.argv[6]
prompt_text = sys.argv[7]
expected_synthetic_burst = int(sys.argv[8])
fixture_path = pathlib.Path(sys.argv[9])
approval_log = pathlib.Path(sys.argv[10])

def fixture_owned_needle(path):
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        record = json.loads(line)
        if record.get("id") != "reply":
            continue
        text = record.get("text") or ""
        start = text.find("<user_response>")
        end = text.find("</user_response>")
        if start != -1 and end > start:
            inner = text[start + len("<user_response>"):end].strip()
            if inner:
                return inner
        return text.strip()
    raise SystemExit(f"fixture {path} has no reply record")

fixture_needle = fixture_owned_needle(fixture_path)
if fixture_needle == reply_marker:
    raise SystemExit(
        "fixture-owned reply token must differ from BURIN_UI_TEST_REPLY_MARKER "
        f"({reply_marker!r}); otherwise assistantReplyObserved is a closed loop"
    )

deadline = time.time() + (180 if mode in ("prompt", "prompt-empty", "prompt-fail") or mode.startswith("consent-") else 90)
snapshot = None
shell_ready_at = None
heartbeat_at_submit = None
accessibility_sequence_at_submit = None
max_heartbeat = 0
saw_heartbeat_progress = False
saw_accessibility_progress = False

def load_snapshot():
    if not state_path.exists():
        return None
    try:
        return json.loads(state_path.read_text())
    except json.JSONDecodeError:
        return None

def conversation_log_text():
    logs = pathlib.Path(expected_root) / ".burin" / "logs"
    if not logs.is_dir():
        return ""
    chunks = []
    for path in sorted(logs.glob("*.md")):
        chunks.append(path.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(chunks)

def approval_records():
    if not approval_log.exists():
        return []
    return [json.loads(line) for line in approval_log.read_text().splitlines() if line.strip()]

def git_output(*args):
    import subprocess
    return subprocess.run(["git", *args], cwd=expected_root, capture_output=True, text=True).stdout.strip()

def streaming_observation_complete(snapshot):
    received_chunks = int(snapshot.get("streamingReceivedChunkCount") or 0)
    if mode == "prompt-empty":
        return received_chunks == 1
    if mode == "prompt-fail":
        return True
    flush_count = int(snapshot.get("streamingFlushCount") or 0)
    return (
        snapshot.get("syntheticStreamingBurst") is True
        and received_chunks >= expected_synthetic_burst
        and flush_count > 0
        and flush_count * 20 < received_chunks
        and int(snapshot.get("streamingMaxBufferedChunkCount") or 0) > 1
    )

while time.time() < deadline:
    app_alive = True
    try:
        os.kill(app_pid, 0)
    except ProcessLookupError:
        app_alive = False

    snapshot = load_snapshot()
    if snapshot is None:
        if not app_alive:
            raise SystemExit("App exited before producing an automation snapshot")
        time.sleep(0.25)
        continue

    observed_root = os.path.realpath(snapshot.get("rootPath") or "")
    observed_file = os.path.realpath(snapshot.get("selectedFilePath") or "")
    heartbeat = int(snapshot.get("mainActorHeartbeat") or 0)
    accessibility_sequence = int(snapshot.get("accessibilityProbeSequence") or 0)
    max_heartbeat = max(max_heartbeat, heartbeat)

    if (
        shell_ready_at is None
        and observed_root == expected_root
        and observed_file == expected_file
        and snapshot.get("fileTreeVisible") is True
        and snapshot.get("editorVisible") is True
        and snapshot.get("llmPanelVisible") is True
    ):
        shell_ready_at = time.time()

    if snapshot.get("promptSubmitted") and heartbeat_at_submit is None:
        heartbeat_at_submit = heartbeat
        accessibility_sequence_at_submit = accessibility_sequence

    if heartbeat_at_submit is not None and heartbeat > heartbeat_at_submit:
        saw_heartbeat_progress = True
    if (
        accessibility_sequence_at_submit is not None
        and accessibility_sequence > accessibility_sequence_at_submit
        and snapshot.get("accessibilityWindowReachable") is True
    ):
        saw_accessibility_progress = True

    mode_passed = False
    if mode in ("prompt", "prompt-empty", "prompt-fail"):
        log_text = conversation_log_text()
        user_in_log = "## User" in log_text and prompt_text in log_text
        mode_passed = (
            snapshot.get("promptSubmitted") is True
            and snapshot.get("userTurnPersisted") is True
            and snapshot.get("harnTurnStarted") is True
            and (
                snapshot.get("assistantReplyObserved") is True
                if mode == "prompt"
                else snapshot.get("turnOutcomeNoticeVisible") is True
                if mode == "prompt-fail"
                else snapshot.get("visibleAssistantReplyObserved") is True
            )
            and streaming_observation_complete(snapshot)
            and user_in_log
            and saw_heartbeat_progress
            and saw_accessibility_progress
        )
    elif mode.startswith("consent-"):
        mode_passed = (
            snapshot.get("promptSubmitted") is True
            and snapshot.get("harnTurnStarted") is True
            and snapshot.get("isProcessing") is False
            and len(approval_records()) >= 2
            and saw_heartbeat_progress
        )
    else:
        # Cancel path: processing started and cancel requested. A stop adds no
        # transcript line (#12877); the turn ending is the idle composer.
        mode_passed = (
            snapshot.get("promptSubmitted") is True
            and snapshot.get("cancelRequested") is True
            and snapshot.get("turnOutcomeNoticeVisible") is False
            and saw_heartbeat_progress
            and saw_accessibility_progress
            and snapshot.get("isProcessing") is False
        )

    if mode_passed:
        break
    if not app_alive:
        raise SystemExit(
            f"App exited before completing UI smoke mode={mode}; last snapshot={snapshot!r}"
        )

    time.sleep(0.25)
else:
    raise SystemExit(f"Timed out waiting for UI smoke mode={mode}; last snapshot={snapshot!r}")

assert snapshot is not None
assert snapshot["engine"] == "native-core", snapshot
assert snapshot["fileTreeVisible"] is True, snapshot
assert snapshot["tabBarVisible"] is True, snapshot
assert snapshot["editorVisible"] is True, snapshot
assert snapshot["llmPanelVisible"] is True, snapshot
assert os.path.realpath(snapshot["rootPath"]) == expected_root, snapshot
assert os.path.realpath(snapshot["selectedFilePath"]) == expected_file, snapshot
assert snapshot["openTabCount"] >= 1, snapshot
assert snapshot.get("promptConfigured") is True, snapshot
assert snapshot.get("promptSubmitted") is True, snapshot
assert saw_heartbeat_progress, f"main actor heartbeat did not advance during checkpoint/prompt: {snapshot}"
assert saw_accessibility_progress, f"window accessibility did not respond after prompt submit: {snapshot}"

if mode in ("prompt", "prompt-empty", "prompt-fail"):
    assert snapshot.get("userTurnPersisted") is True, snapshot
    assert snapshot.get("harnTurnStarted") is True, snapshot
    if mode == "prompt":
        assert snapshot.get("assistantReplyObserved") is True, snapshot
    elif mode == "prompt-fail":
        assert snapshot.get("turnOutcomeNoticeVisible") is True, snapshot
        assert snapshot.get("visibleAssistantReplyObserved") is False, snapshot
    else:
        assert snapshot.get("visibleAssistantReplyObserved") is True, snapshot
    log_text = conversation_log_text()
    assert "## User" in log_text and prompt_text in log_text, log_text
    # Fixture arrival is checked separately from presentation progress: the
    # app must both receive the model-owned reply and expose the expected
    # streaming/coalescing evidence before this phase can finish.
    assert streaming_observation_complete(snapshot), snapshot
elif mode.startswith("consent-"):
    approved = mode == "consent-allow"
    records = approval_records()
    asked = {record["command"] for record in records if record["command"]}
    consent = json.loads((fixture_path.parent / "ui-smoke-consent-commands.json").read_text())
    assert set(consent["approvable"]) <= asked, records
    assert all(record["approved"] is approved for record in records), records
    feature = git_output("--git-dir", "remote.git", "rev-parse", "--verify", "-q", "refs/heads/feature")
    remote_main = git_output("--git-dir", "remote.git", "rev-parse", "refs/heads/main")
    assert remote_main and remote_main != git_output("rev-parse", "HEAD"), "a forced push rewound the remote"
    readme_dirty = "README.md" in git_output("status", "--porcelain", "README.md")
    if approved:
        assert not feature and not readme_dirty, (feature, readme_dirty)
    else:
        assert feature and readme_dirty, (feature, readme_dirty)
else:
    assert snapshot.get("cancelRequested") is True, snapshot

print(json.dumps({"mode": mode, "snapshot": snapshot, "maxHeartbeat": max_heartbeat}, indent=2, sort_keys=True))
PY
  then
    FAILED=1
    dump_failure_diagnostics
    return 1
  fi

  local teardown_status=0
  stop_app_process_tree || teardown_status=$?
  if [[ "${teardown_status}" -ne 0 && "${teardown_status}" -ne 2 ]]; then
    return 1
  fi
  echo "UI product assertions passed; descendant teardown remains partial."
}

run_smoke prompt

python3 - "${PROJECT_PATH}" <<'PY'
import json
import os
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
old = root / ".burin/tool-results/retention-old.txt"
fresh = root / ".burin/tool-results/retention-fresh.txt"
receipt_path = root / ".burin/history-retention-receipt.json"
if old.exists() or not fresh.exists() or not receipt_path.exists():
    raise SystemExit("native project-open retention did not remove only the expired artifact")
receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
assert receipt.get("schema_version") == 1, receipt
assert os.path.realpath(receipt.get("project_root") or "") == os.path.realpath(root), receipt
assert receipt.get("outcome") == "swept", receipt
assert receipt.get("tool_results_removed") == 1, receipt
assert not receipt.get("errors", []), receipt
print("Native project-open retention: exact production path passed")
PY

run_smoke prompt-empty
run_smoke prompt-fail
run_smoke prompt-cancel

# The remote is one commit ahead, so a forced push would rewind it, and
# README.md holds uncommitted work a discard would destroy.
smoke_git=(git -C "${PROJECT_PATH}" -c user.name="Burin UI Smoke" -c user.email=ui-smoke@burin.local)
"${smoke_git[@]}" init -q --bare -b main remote.git
echo remote.git >> "${PROJECT_PATH}/.git/info/exclude"
"${smoke_git[@]}" remote add origin "${PROJECT_PATH}/remote.git"
# A local `main` behind the remote makes `+main` a real rewind, whatever
# init.defaultBranch names the first branch.
"${smoke_git[@]}" branch -M main
printf 'ahead\n' >> "${FILE_PATH}"
"${smoke_git[@]}" commit -q -am "remote ahead"
"${smoke_git[@]}" push -q origin HEAD:main HEAD:feature
"${smoke_git[@]}" reset -q --hard HEAD~1
printf 'uncommitted\n' >> "${FILE_PATH}"
# An untrusted folder keeps commands off before any card, so trust it.
python3 - "${RETENTION_HOME}/workspace-trust.json" "${PROJECT_PATH}" <<'PY'
import hashlib
import json
import os
import sys

out, project = sys.argv[1], sys.argv[2]
stamp = "2026-01-01T00:00:00.000Z"
entries = [
    {"id": "sha256:" + hashlib.sha256(path.encode()).hexdigest(), "path": path,
     "trustLevel": "trusted", "createdAt": stamp, "updatedAt": stamp}
    for path in sorted({project, os.path.realpath(project)})
]
with open(out, "w", encoding="utf-8") as handle:
    json.dump({"version": 1, "entries": entries}, handle, indent=2)
PY

run_smoke consent-deny
run_smoke consent-allow

echo "UI smoke passed for native-core prompt, empty-response, provider-failure, cancel, and approval paths."
