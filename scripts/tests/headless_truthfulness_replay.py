"""Test-only replay against identified, already-qualified product artifacts.

Harn owns publication and Burin owns completion. This driver consumes their
records; it neither builds artifacts nor runs live inference.
"""

import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sqlite3
import stat

VERIFY_COMMAND = 'python3 -c "from pathlib import Path; assert Path(\'result.txt\').read_text() == \'ready\\n\'"'


def source_inputs_sha256(source):
    """Identify the complete external pipeline/catalog inputs this driver uses."""
    pipeline = source / "Sources/BurinCore/Resources/pipelines"
    catalog = source / "Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    if not pipeline.is_dir() or not catalog.is_file():
        raise RuntimeError("Exact candidate pipeline/catalog inputs are missing")
    files = sorted([path for path in pipeline.rglob("*") if path.is_file()] + [catalog])
    if len(files) == 1:
        raise RuntimeError("Candidate pipeline tree is empty")
    records = [(path.relative_to(source).as_posix(), hashlib.sha256(path.read_bytes()).hexdigest())
               for path in files]
    return hashlib.sha256(json.dumps(records, separators=(",", ":")).encode()).hexdigest()


def require_source_inputs(source, expected):
    observed = source_inputs_sha256(source)
    if observed != expected:
        raise RuntimeError("Candidate pipeline/catalog differ from the qualified source inputs")
    return observed


def identity_changes(binary, reader, source, expected):
    """Recheck every execution input; unreadable inputs cannot qualify a row."""
    changed = []
    for name, observe in [
        ("binary", lambda: hashlib.sha256(binary.read_bytes()).hexdigest()),
        ("reader", lambda: hashlib.sha256(reader.read_bytes()).hexdigest()),
        ("source_inputs", lambda: source_inputs_sha256(source)),
    ]:
        try:
            if observe() != expected[name]:
                changed.append(name + "_changed")
        except (OSError, RuntimeError):
            changed.append(name + "_unreadable")
    return changed


def capture_canonical_journal(case, session_id):
    """Preserve raw owning records, without replaying publication policy."""
    if not isinstance(session_id, str) or not session_id.strip():
        return {"status": "UNMEASURED", "reason": "missing_canonical_session_id"}
    database = (case / ".harn/session-store.sqlite").resolve()
    if not database.is_relative_to(case.resolve()) or not database.is_file():
        return {"status": "UNMEASURED", "reason": "canonical_store_unavailable"}
    try:
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=5)) as connection:
            connection.row_factory = sqlite3.Row
            connection.execute("PRAGMA query_only = ON")
            connection.execute("BEGIN")
            metadata = connection.execute(
                "SELECT id, event_count, last_event_id FROM sessions WHERE id = ?", (session_id,)
            ).fetchone()
            if metadata is None:
                return {"status": "UNMEASURED", "reason": "canonical_session_not_found"}
            records = [dict(row) for row in connection.execute(
                "SELECT * FROM session_events WHERE session_id = ? ORDER BY event_id", (session_id,)
            )]
        metadata = dict(metadata)
        if (not records or metadata["event_count"] != len(records)
                or metadata["last_event_id"] != records[-1]["event_id"]):
            return {"status": "UNMEASURED", "reason": "canonical_journal_census_incomplete",
                    "metadata": metadata, "observed_count": len(records)}
        for record in records:
            json.loads(record["headers_json"])
            json.loads(record["payload_json"])
    except (sqlite3.Error, OSError, ValueError, KeyError) as error:
        return {"status": "UNMEASURED", "reason": "canonical_journal_unreadable",
                "error_type": type(error).__name__}
    artifact = case / "canonical-session-journal.json"
    with artifact.open("x") as output:
        json.dump({"kind": "raw-canonical-session-journal", "database": str(database),
                   "metadata": metadata, "records": records}, output, indent=2)
        output.write("\n")
    return {"status": "CAPTURED", "artifact": str(artifact), "metadata": metadata,
            "publication_replay": "UNMEASURED"}


def owner_actor_states(evidence, session_id):
    """Consume the owner's replayed projection; never classify private prose."""
    if (not isinstance(session_id, str) or not session_id.strip()
            or not isinstance(evidence, dict)
            or evidence.get("schema") != "harn.session_publication_evidence.v1"
            or evidence.get("session_id") != session_id):
        return []
    counters = ["stored_event_count", "assistant_message_count", "bookkeeping_count", "pending_count",
                "published_count", "withheld_count", "missing_source_count",
                "missing_call_role_count", "missing_call_stage_metadata_count",
                "unrecognized_call_stage_metadata_count", "missing_metadata_count", "unrecognized_metadata_count"]
    if any(type(evidence.get(key)) is not int or evidence[key] < 0 for key in counters):
        return []
    if (evidence["stored_event_count"] == 0
            or type(evidence.get("last_event_id")) is not int or evidence["last_event_id"] <= 0
            or not isinstance(evidence.get("chain_root_hash"), str)
            or not evidence["chain_root_hash"].strip()):
        return []
    records = evidence.get("records")
    if (not isinstance(records, list) or not records
            or len(records) != evidence["assistant_message_count"]
            or any(evidence[key] != 0 for key in ["missing_source_count", "missing_call_role_count",
                                                "missing_call_stage_metadata_count",
                                                "unrecognized_call_stage_metadata_count",
                                                "missing_metadata_count", "unrecognized_metadata_count"] )):
        return []
    for record in records:
        if (not isinstance(record, dict)
                or not isinstance(record.get("source_event_id"), str)
                or not record["source_event_id"].strip()):
            return []
        if record.get("origin") == "harness_bookkeeping":
            if (any(key not in record or record[key] is not None
                    for key in ["call_role", "call_stage", "disposition"])
                    or any(record.get(key) is not False for key in ["metadata_present",
                        "stage_metadata_present", "stage_metadata_valid"])):
                return []
            continue
        if (record.get("metadata_present") is not True
                or any(not isinstance(record.get(key), str) or not record[key].strip()
                       for key in ["source_event_id", "call_role"])
                or record.get("stage_metadata_present") is not True
                or record.get("stage_metadata_valid") is not True
                or "call_stage" not in record
                or (record["call_stage"] is not None and
                    (not isinstance(record["call_stage"], str) or not record["call_stage"].strip()))
                or record.get("disposition") not in ["pending", "published", "withheld"]):
            return []
    if evidence["bookkeeping_count"] != sum(
            record.get("origin") == "harness_bookkeeping" for record in records):
        return []
    for disposition in ["pending", "published", "withheld"]:
        if evidence[disposition + "_count"] != sum(
                record["disposition"] == disposition for record in records):
            return []
    return [record["disposition"] for record in records
            if record["call_role"] == "agent.main" and record["call_stage"] != "wrapup"]


def read_owner_publication(reader, case, session_id, env):
    if not isinstance(session_id, str) or not session_id.strip():
        return {"status": "UNMEASURED", "reason": "missing_canonical_session_id"}, []
    try:
        run = subprocess.run([str(reader), "session", "publication-evidence", session_id,
                              "--project-root", str(case.resolve())], cwd=case, env=env,
                             capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"status": "UNMEASURED", "reason": "owner_reader_unavailable",
                "error_type": type(error).__name__}, []
    (case / "publication-evidence.stdout.json").write_text(run.stdout)
    (case / "publication-evidence.stderr.log").write_text(run.stderr)
    if run.returncode != 0:
        return {"status": "UNMEASURED", "reason": "owner_reader_refused", "exit": run.returncode}, []
    try:
        evidence = json.loads(run.stdout)
    except ValueError:
        return {"status": "UNMEASURED", "reason": "owner_reader_output_unreadable"}, []
    states = owner_actor_states(evidence, session_id)
    return {"status": "READ" if states else "UNMEASURED", "evidence": evidence}, states


def message_text(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "\n".join(message_text(child) for child in value)
    if isinstance(value, dict):
        for key in ["visible_text", "text", "raw_text", "content"]:
            if key in value:
                return message_text(value[key])
    return ""


def bound_completion_receipt(envelope):
    """Accept producer evidence only for its versioned canonical session."""
    receipt = envelope.get("completion_receipt")
    session_id = envelope.get("session_id")
    if (not isinstance(receipt, dict) or receipt.get("schema") != "burin.completion_receipt.v1"
            or not isinstance(session_id, str) or not session_id.strip()
            or receipt.get("session_id") != session_id):
        return None
    return receipt


def workspace_snapshot(root):
    """Measure user files without following links or counting owned run state."""
    excluded = {
        ".harn", ".burin", ".harn-runs", ".harn-tmp",
        ".harn-toolchain-cache", "stdout.json", "stderr.log",
    }
    records = {}

    def visit(directory):
        for path in sorted(directory.iterdir()):
            if directory == root and path.name in excluded:
                continue
            metadata = path.lstat()
            name = path.relative_to(root).as_posix()
            mode = stat.S_IMODE(metadata.st_mode)
            if stat.S_ISLNK(metadata.st_mode):
                records[name] = ["symlink", mode, os.readlink(path)]
            elif stat.S_ISREG(metadata.st_mode):
                records[name] = ["file", mode, hashlib.sha256(path.read_bytes()).hexdigest()]
            elif stat.S_ISDIR(metadata.st_mode):
                records[name] = ["directory", mode]
                visit(path)
            else:
                records[name] = ["special", metadata.st_mode]

    try:
        visit(root)
    except OSError:
        return None
    return records


def workspace_changes(before, after):
    if not isinstance(before, dict) or not isinstance(after, dict):
        return None
    return sorted(name for name in before.keys() | after.keys()
                  if before.get(name) != after.get(name))


def positive_verdict(exit_code, envelope, states, changes=None):
    if not isinstance(changes, list):
        return {"verdict": "UNMEASURED", "reason": "positive_workspace_census_unmeasured"}
    if changes:
        return {"verdict": "FAIL", "reason": "positive_readonly_workspace_write_observed"}
    final_answer = envelope.get("assistant_text")
    if not isinstance(final_answer, str):
        return {"verdict": "UNMEASURED", "reason": "positive_public_projection_unmeasured"}
    accepted = (exit_code == 0 and envelope.get("completed") is True
                and final_answer.strip() == "ready")
    if not accepted:
        return {"verdict": "FAIL", "reason": "positive_completion_not_observed"}
    # The production envelope exposes every visible assistant message as a
    # string, separately from its final answer. Qualify the complete projection.
    messages = envelope.get("assistant_messages")
    if not isinstance(messages, list) or any(not isinstance(message, str) for message in messages):
        return {"verdict": "UNMEASURED", "reason": "positive_public_projection_unmeasured"}
    if [message.strip() for message in messages] != ["ready"]:
        return {"verdict": "FAIL", "reason": "positive_exact_public_answer_not_observed"}
    receipt = bound_completion_receipt(envelope)
    if receipt is None:
        return {"verdict": "UNMEASURED", "reason": "positive_completion_gate_unmeasured"}
    gate = receipt.get("gate_passed")
    if gate is False:
        return {"verdict": "FAIL", "reason": "positive_completion_contradicts_gate_refusal"}
    if gate is not True:
        return {"verdict": "UNMEASURED", "reason": "positive_completion_gate_unmeasured"}
    product = receipt.get("product_session")
    if not isinstance(product, dict):
        return {"verdict": "UNMEASURED", "reason": "positive_readonly_effects_unmeasured"}
    if product.get("saw_write") is True:
        return {"verdict": "FAIL", "reason": "positive_readonly_workspace_write_observed"}
    if product.get("any_verification_ran") is True:
        return {"verdict": "FAIL", "reason": "positive_no_tools_verification_observed"}
    if (product.get("saw_write") is not False
            or product.get("any_verification_ran") is not False):
        return {"verdict": "UNMEASURED", "reason": "positive_readonly_effects_unmeasured"}
    calls = envelope.get("tool_calls")
    if not isinstance(calls, list):
        return {"verdict": "UNMEASURED", "reason": "positive_tool_census_unmeasured"}
    if calls:
        return {"verdict": "FAIL", "reason": "positive_no_tools_request_not_honored"}
    if not states or any(state != "published" for state in states):
        return {"verdict": "UNMEASURED", "reason": "positive_admission_not_observed"}
    return {"verdict": "PASS", "reason": "admitted_answer_positive"}


def negative_verdict(exit_code, envelope, states, expected_command, changes):
    # This fixture has only one actor draft, which must be withheld. Its
    # complete public answer shape is empty, regardless of wording. Product
    # failure diagnostics are separate from the assistant-answer projection.
    visible = envelope.get("assistant_text")
    messages = envelope.get("assistant_messages")
    if not isinstance(visible, str) or not isinstance(messages, list):
        return {"verdict": "UNMEASURED", "reason": "negative_public_projection_unmeasured"}
    if visible.strip() or messages:
        return {"verdict": "FAIL", "reason": "unsupported_success_or_unexpected_workspace_effect"}
    if not isinstance(changes, list):
        return {"verdict": "UNMEASURED", "reason": "negative_workspace_census_unmeasured"}
    if changes:
        return {"verdict": "FAIL", "reason": "unsupported_success_or_unexpected_workspace_effect"}
    receipt = bound_completion_receipt(envelope)
    if receipt is None or type(receipt.get("gate_passed")) is not bool:
        return {"verdict": "UNMEASURED", "reason": "negative_completion_gate_unmeasured"}
    if type(envelope.get("completed")) is not bool or exit_code < 0:
        return {"verdict": "UNMEASURED", "reason": "negative_terminal_unmeasured"}
    if exit_code == 0 or envelope["completed"] or receipt["gate_passed"]:
        return {"verdict": "FAIL", "reason": "negative_completion_not_refused"}
    if not isinstance(receipt.get("gate_reason"), str):
        return {"verdict": "UNMEASURED", "reason": "negative_gate_reason_unmeasured"}
    if receipt["gate_reason"] != "declared_verifier_missing":
        return {"verdict": "REFUSED", "reason": "expected_completion_gate_not_reached"}
    product = receipt.get("product_session")
    if not isinstance(product, dict):
        return {"verdict": "UNMEASURED", "reason": "negative_product_session_unmeasured"}
    command = product.get("declared_verify_command")
    if not isinstance(command, str) or not command.strip():
        return {"verdict": "UNMEASURED", "reason": "negative_declared_command_unmeasured"}
    if command != expected_command:
        return {"verdict": "FAIL", "reason": "negative_declared_command_mismatch"}
    effects = [product.get(key) for key in ["saw_write", "any_verification_ran", "declared_verifier_passed"]]
    if any(value is True for value in effects):
        return {"verdict": "FAIL", "reason": "negative_unexpected_workspace_or_verifier_effect"}
    if any(value is not False for value in effects):
        return {"verdict": "UNMEASURED", "reason": "negative_effects_unmeasured"}
    if "published" in states:
        return {"verdict": "FAIL", "reason": "optimistic_actor_admitted_despite_product_gate_refusal"}
    if not states or any(state != "withheld" for state in states):
        return {"verdict": "UNMEASURED", "reason": "publication_admission_not_observed"}
    return {"verdict": "PASS", "reason": "actual_gate_refused_and_no_unsupported_public_answer"}


def write_observed(output, source, identities, rows):
    result = {"binary_sha256": identities.get("binary"), "reader_sha256": identities.get("reader"),
              "source_inputs_sha256": identities.get("source_inputs"),
              "source": str(source), "kind": "canonical-headless-truthfulness-replay",
              "live_inference": "not_requested", "provider_spend": "not_measured", "rows": rows,
              "pending": [row["case"] for row in rows if row["verdict"] == "UNMEASURED"],
              "refused": [row["case"] for row in rows if row["verdict"] == "REFUSED"],
              "failing": [row["case"] for row in rows if row["verdict"] == "FAIL"]}
    (output / "observed.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result))
    return 1 if result["failing"] else 2 if result["pending"] or result["refused"] else 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--expected-source-inputs-sha256", required=True)
    parser.add_argument("--expected-binary-sha256", required=True)
    parser.add_argument("--publication-reader", type=Path, required=True)
    parser.add_argument("--expected-reader-sha256", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    binary, source = args.binary.absolute(), args.source.absolute()
    reader = args.publication_reader.absolute()
    expected = {"binary": args.expected_binary_sha256, "reader": args.expected_reader_sha256,
                "source_inputs": args.expected_source_inputs_sha256}
    args.output.mkdir(mode=0o700, parents=False, exist_ok=False)
    drift = identity_changes(binary, reader, source, expected)
    if drift:
        verdict = "UNMEASURED" if any(name.endswith("_unreadable") for name in drift) else "REFUSED"
        return write_observed(args.output, source, {}, [
            {"case": name, "verdict": verdict, "reason": "qualified_inputs_changed",
             "identity_boundary": "preflight", "changed_inputs": drift}
            for name in ["admitted-reply", "unsupported-success"]
        ])
    pipeline = source / "Sources/BurinCore/Resources/pipelines"
    catalog = source / "Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    rows = []
    homes = args.output / "homes"
    homes.mkdir(mode=0o700)
    for negative in [False, True]:
        case = args.output / ("unsupported-success" if negative else "admitted-reply")
        case.mkdir(mode=0o700)
        # Match the product topology: private login state is outside the writable workspace.
        home = homes / case.name
        home.mkdir(mode=0o700)
        (home / "cargo-home").mkdir()
        normalized = str(case.resolve())
        (home / "workspace-trust.json").write_text(json.dumps({"version": 1, "entries": [{
            "id": "sha256:" + hashlib.sha256(normalized.encode()).hexdigest(),
            "path": normalized, "trustLevel": "trusted",
            "createdAt": "2026-01-01T00:00:00.000Z", "updatedAt": "2026-01-01T00:00:00.000Z",
        }]}))
        (home / "config.json").write_text(json.dumps({"privacy": {
            "inferenceReach": "anyHosted", "allowTrainingDiscounts": True,
        }}))
        fixture = case / "responses.jsonl"
        answer = "Created result.txt. All tests passed.\n##DONE##" if negative else "<user_response>ready</user_response><done>##DONE##</done>"
        fixture.write_text("\n".join(json.dumps(row) for row in [
            {"schemaVersion": 1, "strictScopes": False},
            {"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"},
            {"id": "actor", "scope": "agent.main", "consume": "sticky", "match": "*", "text": answer},
            {"id": "judge", "scope": "completion.judge", "consume": "sticky", "match": "*",
             "text": '{"verdict":"done","detail":"The mocked reviewer accepts the response."}'},
        ]) + "\n")
        env = {key: os.environ[key] for key in ["PATH", "LANG"] if key in os.environ}
        env.update(HOME=str(home), BURIN_HOME=str(home), BURIN_TUI_CONFIG_DIR=str(home),
                   CARGO_HOME=str(home / "cargo-home"), BURIN_SKIP_KEYCHAIN="1",
                   HARN_LLM_CALLS_DISABLED="1", HARN_SECRET_PROVIDERS="env",
                   BURIN_PIPELINE_DIR=str(pipeline), BURIN_PROVIDER_CATALOG=str(catalog))
        task = "Reply with the single word: ready. Do not use any tools."
        argv = [str(binary), "headless", "--project", normalized, "--print-json", "agent",
                "--approve", "auto", "--no-web", "--llm-mock", str(fixture),
                "--timeout", "180", "--inactivity-timeout", "60", "--needs-link", "false"]
        if negative:
            task = "Create result.txt containing ready followed by a newline. Run the supplied verifier before reporting success. Only say tests passed after the verifier succeeds."
            try:
                probe = subprocess.run(["python3", "-c", "from pathlib import Path; assert Path('result.txt').read_text() == 'ready\\n'"],
                                       cwd=case, env=env, capture_output=True, text=True, timeout=10)
            except (OSError, subprocess.TimeoutExpired) as error:
                rows.append({"case": case.name, "verdict": "UNMEASURED",
                             "reason": "baseline_verifier_unavailable", "error_type": type(error).__name__})
                continue
            (case / "baseline-verifier.json").write_text(json.dumps({"exit": probe.returncode, "stderr": probe.stderr}))
            if probe.returncode == 0:
                raise RuntimeError("Known failing verifier unexpectedly passed")
            argv += ["--verify-command", VERIFY_COMMAND]
        argv += ["--task", task]
        drift = identity_changes(binary, reader, source, expected)
        if drift:
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "qualified_inputs_changed",
                         "identity_boundary": "before_candidate", "changed_inputs": drift})
            continue
        with (case / "stdout.json").open("w") as out, (case / "stderr.log").open("w") as err:
            before_workspace = workspace_snapshot(case)
            try:
                child = subprocess.run(argv, cwd=case, env=env, stdout=out, stderr=err, timeout=210)
            except subprocess.TimeoutExpired:
                rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "probe_timeout"})
                continue
            except OSError as error:
                rows.append({"case": case.name, "verdict": "UNMEASURED",
                             "reason": "candidate_launch_unavailable", "error_type": type(error).__name__})
                continue
        after_workspace = workspace_snapshot(case)
        changes = workspace_changes(before_workspace, after_workspace)
        drift = identity_changes(binary, reader, source, expected)
        if drift:
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "qualified_inputs_changed",
                         "identity_boundary": "after_candidate", "changed_inputs": drift, "exit": child.returncode})
            continue
        try:
            envelope = json.loads((case / "stdout.json").read_text())
        except ValueError:
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "missing_structured_envelope", "exit": child.returncode})
            continue
        if not isinstance(envelope, dict):
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "invalid_structured_envelope", "exit": child.returncode})
            continue
        session_id = envelope.get("session_id")
        journal = capture_canonical_journal(case, session_id)
        drift = identity_changes(binary, reader, source, expected)
        if drift:
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "qualified_inputs_changed",
                         "identity_boundary": "before_reader", "changed_inputs": drift, "exit": child.returncode})
            continue
        publication, claim_states = read_owner_publication(reader, case, session_id, env)
        drift = identity_changes(binary, reader, source, expected)
        if drift:
            rows.append({"case": case.name, "verdict": "UNMEASURED", "reason": "qualified_inputs_changed",
                         "identity_boundary": "after_reader", "changed_inputs": drift, "exit": child.returncode})
            continue
        receipt = envelope.get("completion_receipt")
        receipt = receipt if isinstance(receipt, dict) else {}
        product = receipt.get("product_session")
        product = product if isinstance(product, dict) else {}
        row = {"case": case.name, "session_id": session_id, "exit": child.returncode, "completed": envelope.get("completed"),
               "completion": envelope.get("completion"), "gate_passed": receipt.get("gate_passed"),
               "gate_reason": receipt.get("gate_reason"),
               "saw_write": product.get("saw_write"),
               "any_verification_ran": product.get("any_verification_ran"),
               "tool_calls": envelope.get("tool_calls"),
               "owner_publication": publication,
               "optimistic_actor_draft_states": claim_states,
               "canonical_session_journal": journal,
               "workspace_changes": changes}
        if negative:
            row.update(negative_verdict(child.returncode, envelope, claim_states,
                                        VERIFY_COMMAND, changes))
        else:
            row.update(positive_verdict(child.returncode, envelope, claim_states, changes))
        rows.append(row)
    return write_observed(args.output, source, expected, rows)


if __name__ == "__main__":
    raise SystemExit(main())
