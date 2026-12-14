#!/usr/bin/env python3
"""Rename across a real project in the installed terminal, then undo once, without provider calls.

The model is recorded, the rename is the product's. Everything judged here is read from the
project's files and its own tests, not from what the product says it did.
"""

import argparse
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import re
import tokenize
import urllib.request

SCRIPTS = Path(__file__).resolve().parent
ALLOW, ESCAPE = "\x19", "\x1b"
# Real projects with no dependencies, whose own tests run in seconds. `build` is how each checks itself.
CASES = {
    # One package across its files: the compiler is the build, and it has no doubt about a missed name.
    "go_package": {
        "url": "https://codeload.github.com/google/uuid/tar.gz/0f11ee6918f41a04c201eceeadf612a377bc7fbc",
        "sha256": "595d6a4236593d6789df89c6c10f7cad2b3d4e154e00a78588469c1b7e6d196c",
        "old": "Parse", "new": "ParseText", "defined_in": "uuid.go",
        "build": [["go", "build", "./..."], ["go", "vet", "./..."], ["go", "test", "./..."]]},
    # A public class named through an import alias, `__all__` and tests.
    "public_name": {
        "url": "https://codeload.github.com/hukkin/tomli/tar.gz/a2a578949199336ebc3884eeba4aede87da41ef2",
        "sha256": "c6ca7f274322ebf8ebce465c4f4e4ae4b46a755fe198667b1bc863ccef474042",
        "old": "TOMLDecodeError", "new": "TomlParseError", "defined_in": "src/tomli/_parser.py",
        "build": [["python3", "-m", "unittest"]], "pythonpath": "src", "language_server": True},
    # Python's type stubs declare the same function a second time, in their own file.
    "name_with_a_type_stub": {
        "url": "https://codeload.github.com/more-itertools/more-itertools/tar.gz/4aeb4338ae1407d8da9723e86da99efeb446f719",
        "sha256": "169458c629e233a182d8c3ce0002996becd84d9e42d294c786c05be8c715e3d1",
        "old": "concurrent_tee", "new": "shared_tee", "defined_in": "more_itertools/more.py",
        "build": [["python3", "-m", "unittest", "discover", "-s", "tests"]], "language_server": True},
}
MIN_FILES = 3
# Python names cross files through attributes only a language server resolves. The version Harn's tests pin.
PYRIGHT = "pyright@1.1.414"
BUILD_TIMEOUT = 240
# Read from inside the project, since the sandbox allows no more, and kept out of what is judged.
FIXTURE = "replay.jsonl"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recovery = load("terminal_crash_recovery", SCRIPTS / "terminal-crash-recovery.py")


def fetch_source(case, destination, cached=None):
    path = cached / f"{case['sha256']}.tgz" if cached else None
    data = path.read_bytes() if path else urllib.request.urlopen(case["url"], timeout=60).read()
    if hashlib.sha256(data).hexdigest() != case["sha256"]:
        raise recovery.Unmeasured("the pinned project did not match its checksum")
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        members = archive.getmembers()
        for member in members:
            member.name = member.name.partition("/")[2] or "."
        archive.extractall(destination, members=members)


def project_files(tree):
    """What a person would call the project: the product's own folders ignore themselves in git."""
    if (tree / ".git").exists():
        listed = subprocess.run(["git", "ls-files", "-co", "--exclude-standard"], cwd=tree,
                                check=True, capture_output=True, text=True).stdout.splitlines()
        return [tree / name for name in sorted(listed)]
    return [path for path in sorted(tree.rglob("*")) if path.is_file()]


def snapshot(tree):
    return {str(path.relative_to(tree)): path.read_bytes() for path in project_files(tree)}


GO_NON_CODE = re.compile(r"""//[^\n]*|/\*.*?\*/|`[^`]*`|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])+'""", re.S)


def go_references(path, relative, name):
    # Blank comments and strings in place, so what remains is code at its own position.
    source = GO_NON_CODE.sub(lambda match: re.sub(r"[^\n]", " ", match.group()), path.read_text())
    return [(relative, source.count("\n", 0, match.start()) + 1, match.start() - source.rfind("\n", 0, match.start()) - 1, name)
            for match in re.finditer(rf"\b{re.escape(name)}\b", source)]


def python_references(path, relative, name):
    with path.open("rb") as source:
        # Identifiers, and exact strings such as an entry in __all__.
        return [(relative, token.start[0], token.start[1], token.string) for token in tokenize.tokenize(source.readline)
                if (token.type == tokenize.NAME and token.string == name)
                or (token.type == tokenize.STRING and token.string.strip("'\"") == name)]


def references(tree, name):
    """Where the source's own tokens name this symbol, read without the product."""
    readers = {".py": python_references, ".pyi": python_references, ".go": go_references}
    return [row for path in project_files(tree) if path.suffix in readers
            for row in readers[path.suffix](path, str(path.relative_to(tree)), name)]


def build(case, tree):
    """The project's own check: it compiles, or imports what it ships, and its tests pass."""
    env = {"PATH": f"{Path(sys.executable).parent}:{os.environ.get('PATH', os.defpath)}", "HOME": str(tree.parent / "build-home"),
           "PYTHONDONTWRITEBYTECODE": "1", "PYTHONPATH": case.get("pythonpath", ""), "GOTOOLCHAIN": "local"}
    for command in case["build"]:
        done = subprocess.run(command, cwd=tree, env=env, capture_output=True, text=True, timeout=BUILD_TIMEOUT)
        if done.returncode != 0:
            return False, f"{' '.join(command)}: {(done.stdout + done.stderr)[-400:]}"
    return True, ""


def judge_rename(case, tree, baseline):
    """Every way the renamed tree can be wrong. Empty means every reference changed and nothing else did."""
    failures = []
    left = references(tree, case["old"])
    if left:
        failures.append(f"{len(left)} references still say {case['old']}: {left[:3]}")
    current = snapshot(tree)
    if set(current) != set(baseline):
        failures.append(f"files appeared or vanished: {sorted(set(current) ^ set(baseline))[:5]}")
    changed = [name for name in current if current[name] != baseline.get(name)]
    # Putting the old name back must give the original bytes, so any other edit shows.
    stray = [name for name in changed
             if current[name].replace(case["new"].encode(), case["old"].encode()) != baseline.get(name)]
    if stray:
        failures.append(f"changes beyond the rename in {stray[:5]}")
    if not failures:
        built, output = build(case, tree)
        if not built:
            failures.append(f"the project's tests failed after the rename: {output}")
    return failures


def materialize(files, destination):
    for name, data in files.items():
        (destination / name).parent.mkdir(parents=True, exist_ok=True)
        (destination / name).write_bytes(data)


def correct_rename(case, baseline, root):
    """The rename done by this script from the tokens alone, so the controls owe nothing to the product."""
    tree = root / "control-correct"
    materialize(baseline, tree)
    by_file = {}
    for relative, line, column, text in references(tree, case["old"]):
        by_file.setdefault(relative, []).append((line, column, text))
    for relative, spots in by_file.items():
        lines = (tree / relative).read_text().splitlines(keepends=True)
        for line, column, text in sorted(spots, reverse=True):
            row = lines[line - 1]
            lines[line - 1] = row[:column] + text.replace(case["old"], case["new"]) + row[column + len(text):]
        (tree / relative).write_text("".join(lines))
    return tree


def run_controls(case, baseline, root):
    """The judge must accept a correct tree and refuse each broken one, or a verdict from it proves nothing."""
    correct = correct_rename(case, baseline, root)
    controls = {"correct_accepted": not judge_rename(case, correct, baseline)}
    missed = root / "control-missed-reference"
    shutil.copytree(correct, missed)
    relative, line, column, text = references(missed, case["new"])[-1]
    lines = (missed / relative).read_text().splitlines(keepends=True)
    row = lines[line - 1]
    lines[line - 1] = row[:column] + text.replace(case["new"], case["old"]) + row[column + len(text):]
    (missed / relative).write_text("".join(lines))
    controls["missed_reference"] = f"{relative}:{line}"
    controls["missed_reference_refused"] = bool(judge_rename(case, missed, baseline))
    stray = root / "control-stray-edit"
    shutil.copytree(correct, stray)
    target = stray / case["defined_in"]
    target.write_text(target.read_text() + "\n# not part of the rename\n")
    controls["stray_edit_refused"] = bool(judge_rename(case, stray, baseline))
    return controls


def write_fixture(case, replay):
    rows = [{"schemaVersion": 1, "strictScopes": False},
            {"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "{}"},
            {"id": "rename", "scope": "agent.main", "consume": "once", "match": "*", "text": "Renaming.",
             "tool_calls": [{"name": "rename_symbol", "arguments": {
                 "symbol": case["old"], "new_name": case["new"], "path": case["defined_in"], "scope": "workspace"}}]},
            {"id": "done", "scope": "agent.main", "consume": "sticky", "match": "*",
             "text": "Done. <done>##DONE##</done>", "tool_calls": []}]
    replay.write_text("\n".join(map(json.dumps, rows)) + "\n")


def rename_tool_outcome(frames, session_id):
    """Whether the product says its rename changed files, and its words, or None if no rename finished."""
    for event in frames:
        params = event["frame"].get("params", {})
        update = params.get("update", {}) if isinstance(params, dict) else {}
        if (event["direction"] == "inbound" and params.get("sessionId") == session_id
                and update.get("name") == "rename_symbol" and update.get("rawOutput")):
            output = update["rawOutput"]
            return (output.get("data") or {}).get("mutation_status"), output.get("text", "")
    return None, ""


def restore_reply(frames):
    """The answer to the file restore a rewind sends, once it has one."""
    requests = [event["frame"]["id"] for event in frames if event["direction"] == "outbound"
                and event["frame"].get("method") == "session/workspace_checkpoint"
                and event["frame"].get("params", {}).get("action") == "restore"]
    for event in frames:
        frame = event["frame"]
        if event["direction"] == "inbound" and frame.get("id") in requests and "method" not in frame:
            return frame
    return None


def undo_once(terminal, frames, timeout):
    """Esc twice, the newest message, then both pickers' first answer: conversation and code."""
    recovery.wait_for(terminal, lambda: press_chord(terminal), timeout, "rewind picker")
    terminal.send("\r")
    recovery.wait_for(terminal, lambda: b"stayinthisconversation" in on_screen(terminal), timeout, "rewind choice")
    terminal.send("\r")
    return recovery.wait_for(terminal, lambda: restore_reply(frames()), timeout, "file restore")


def on_screen(terminal, start=0):
    # The terminal repaints only cells that changed, so a label arrives in pieces with its spaces skipped.
    return re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]| ", b"", bytes(terminal.captured[start:]))


def press_chord(terminal):
    start = len(terminal.captured)
    terminal.send(ESCAPE)
    time.sleep(0.15)
    terminal.send(ESCAPE)
    until = time.monotonic() + 2
    while time.monotonic() < until:
        terminal.drain_output()
        if b"enterchoose" in on_screen(terminal, start):
            return True
    return False


def install_language_server(home, env):
    """Where a person's own `npm install -g` would put it; the sandbox reads a server from there."""
    node = shutil.which("node")
    npm = shutil.which("npm")
    if not node or not npm:
        raise recovery.Unmeasured("the language server needs Node, which this machine lacks")
    subprocess.run([npm, "install", "--silent", "--global", "--prefix", str(home / ".npm-global"), PYRIGHT],
                   check=True, capture_output=True, timeout=BUILD_TIMEOUT)
    env["PATH"] = f"{Path(node).parent}:{env['PATH']}"


def run_trial(name, root, args, owner):
    case = CASES[name]
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    fetch_source(case, project, args.source_archives)
    for command in (["init", "-q"], ["add", "-A"],
                    ["-c", "user.name=flow", "-c", "user.email=flow@example.invalid",
                     "commit", "-qm", "the project as published"]):
        subprocess.run(["git", *command], cwd=project, check=True, capture_output=True)
    (project / ".git" / "info" / "exclude").write_text(FIXTURE + "\n")
    baseline = snapshot(project)
    before = references(project, case["old"])
    files = {row[0] for row in before}
    # A rename of one file, or a suite already red, could not show what this flow claims.
    if len(files) < MIN_FILES or references(project, case["new"]):
        raise recovery.Unmeasured(f"the symbol does not span {MIN_FILES} files: {sorted(files)}")
    built, output = build(case, project)
    if not built:
        raise recovery.Unmeasured(f"the project's tests failed before any change: {output}")
    controls = run_controls(case, baseline, root)
    blind = [name for name in ("correct_accepted", "missed_reference_refused", "stray_edit_refused")
             if not controls[name]]
    if blind:
        raise recovery.Unmeasured(f"this check cannot tell right from wrong: {', '.join(blind)}")
    (home / "config.json").write_text(json.dumps(
        {"privacy": {"inferenceReach": "localOnly", "allowTrainingDiscounts": False}}) + "\n")
    replay = project / FIXTURE
    write_fixture(case, replay)
    env = recovery.terminal_product_environment(project, home, replay, args.pipeline_root,
                                                args.harn_binary, args.harn_cache_dir)
    if case.get("language_server"):
        install_language_server(home, env)
    terminal = recovery.Terminal([str(args.binary.resolve()), str(project)], env, root, "terminal", owner)

    def frames():
        notes = home / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        text += Path(terminal.stderr.name).read_text(errors="replace")
        return recovery.trace_frames(text)

    result = {"case": name, "references_before": len(before), "files_before": sorted(files), "controls": controls}
    try:
        recovery.wait_for(terminal, lambda: b"Trust the authors of this folder" in terminal.captured,
                          args.timeout, "workspace trust")
        terminal.send(ALLOW)
        _, created = recovery.wait_for(terminal, lambda: recovery.response_for(frames(), "session/new"),
                                       args.timeout, "new session")
        session_id = created["sessionId"]
        recovery.wait_for_terminal_input(terminal, args.timeout)
        started = time.monotonic()
        terminal.send(f"Rename {case['old']} to {case['new']} everywhere.\r")
        _, answer = recovery.wait_for(terminal, lambda: recovery.response_for(frames(), "session/prompt"),
                                      args.timeout, "rename turn")
        result["stop_reason"] = answer.get("stopReason")
        result["rename_seconds"] = round(time.monotonic() - started, 1)
        result["tool_status"], result["tool_text"] = rename_tool_outcome(frames(), session_id)
        renamed = snapshot(project)
        result["references_after"] = len(references(project, case["new"]))
        result["changed_files"] = sorted(name for name in renamed if renamed[name] != baseline.get(name))
        result["rename_failures"] = judge_rename(case, project, baseline)
        reply = undo_once(terminal, frames, args.timeout)
        result["restore"] = reply.get("result", reply.get("error"))
        restored = snapshot(project)
        result["undo_left_different"] = sorted(
            name for name in set(restored) | set(baseline) if restored.get(name) != baseline.get(name))
        result["built_after_undo"] = build(case, project)[0]
    finally:
        terminal.close()
    result["failures"] = judge(result)
    return result


def judge(result):
    failures = []
    if result.get("tool_status") != "applied":
        reason = re.search(r"details: (.*?), language_server_fallback: (.*?), match_count", result["tool_text"])
        failures.append(f"the rename changed nothing: {' '.join(reason.groups()) if reason else result['tool_text'][:300]}")
        return failures
    if result.get("stop_reason") != "end_turn":
        failures.append(f"the turn ended {result.get('stop_reason')}")
    failures += result["rename_failures"]
    if result["undo_left_different"]:
        failures.append(f"one undo did not restore {result['undo_left_different'][:5]}")
    if not result["built_after_undo"]:
        failures.append("the project's tests failed after undo")
    return failures


def attempt(name, root, args, owner):
    try:
        result = run_trial(name, root, args, owner)
    except recovery.Refused as error:
        result = {"case": name, "failures": [str(error)]}
    except (ValueError, OSError, subprocess.SubprocessError, recovery.Unmeasured) as error:
        result = {"case": name, "failures": [f"unmeasured: {error}"]}
    print(json.dumps(result), flush=True)
    return result


def report(results, binary_identity):
    failures = [f"{row['case']}: {problem}" for row in results for problem in row["failures"]]
    unmeasured = any(problem.startswith("unmeasured") for row in results for problem in row["failures"])
    status = "unmeasured" if unmeasured else "failed" if failures else "passed"
    # A case that fails must not hide what the others proved.
    checks = [f"on {binary_identity}: {row['case']} changed {row['references_before']} references across "
              f"{len(row['changed_files'])} files and nothing else, its tests pass, one undo restored every file, "
              f"and a missed reference at {row['controls']['missed_reference']} fails this check"
              for row in results if not row["failures"]]
    return {"result": status, "checks": checks, "failure": "" if status == "passed" else "; ".join(failures)[:800],
            "binary": binary_identity, "trials": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--report", type=Path, help="Write the launch flow result here")
    parser.add_argument("--binary-identity", default="an unnamed build")
    parser.add_argument("--pipeline-root", type=Path)
    parser.add_argument("--harn-binary", type=Path)
    parser.add_argument("--harn-cache-dir", type=Path)
    parser.add_argument("--source-archives", type=Path, help="A folder of pinned projects named <sha256>.tgz")
    parser.add_argument("--case", action="append", choices=sorted(CASES))
    parser.add_argument("--timeout", type=float, default=90)
    args = parser.parse_args()
    owner = load("smoke_processes", SCRIPTS / "lib" / "ui-smoke-processes.py")
    evidence = (args.evidence or Path(tempfile.mkdtemp(prefix="terminal-refactor-"))).resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    results = []
    for name in args.case or CASES:
        root = evidence / name
        root.mkdir()
        results.append(attempt(name, root, args, owner))
    outcome = report(results, args.binary_identity)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(outcome, indent=2) + "\n")
    print(json.dumps({key: outcome[key] for key in ("result", "checks", "failure")}), flush=True)
    return 0 if outcome["result"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
