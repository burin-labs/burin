#!/usr/bin/env python3
"""Measure how fast a macOS editor feels, and compare two builds of it.

  ide-perf.py --host MINI doctor                 can this host measure right now?
  ide-perf.py --host MINI selftest               does the rig find a known delay?
  ide-perf.py --host MINI build [REF]            release app bundle for a commit
  ide-perf.py --host MINI run --app APP --trials 10 --out DIR
  ide-perf.py --host MINI run --app HEAD_APP --baseline BASE_APP --trials 10 --out DIR
  ide-perf.py compare BASE.json HEAD.json        paired deltas, 95% intervals

Without --host, a command runs on this Mac and takes over its keyboard, mouse
and screen. --app takes any editor; pick its shortcuts with --keymap and
override one with --key NAME=CHORD. --scenarios limits the run.

A measurement is `valid` or it is `invalid` with reasons. A locked or sleeping
screen, a missing permission, a covered window, input that changed nothing, a
busy host: each invalidates the scenario, and `compare` never counts it.

--no-input needs no permission. It covers launch, memory, idle cost and, for
Burin, one agent turn started through the app's own automation hook.
"""

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import platform
import plistlib
import random
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paced_model import MODEL, PacedModel  # noqa: E402

ROOT = Path.home() / "burin-perf"
REFRESH_MS = 1000 / 60
WINDOW = [1440, 900]
REPLY_MARKER = "PERF-REPLY-COMPLETE"
MODEL_PORT = 18434
# The middle of the editor's text, as window fractions: left, top, right, bottom.
# From the window's top left, in points: past the round buttons, to the sidebar's edge.
TITLE_ICONS, TITLE_TOLERANCE = [74, 2, 236, 36], 20
STANDING = ("title_", "open_folder_", "outline_follows_edits", "after_switch_")
OUTLINE_ROWS = [0.01, 0.58, 0.16, 0.95]
PANELS = {"showFileSidebar": True, "showLLMPanel": True, "showTerminal": True, "showDebugBar": True, "showSessionPane": False,
          "fileTreePosition": "left", "llmPanelPosition": "right", "terminalPosition": "bottom", "bottomPanelSelectedTab": "terminal",
          "fileTreeWidth": 240, "llmPanelWidth": 320, "terminalHeight": 180}
LINE_HEIGHT, EDITOR_INSET = 16, 4  # Burin's, in points.
EDITOR_TEXT = [0.24, 0.27, 0.6, 0.65]

COMMON = {
    "palette": "cmd+shift+p", "quick_open": "cmd+p", "search": "cmd+shift+f", "next_tab": "cmd+shift+]",
    "save": "cmd+s", "settings": "cmd+,", "editor_at": [0.45, 0.4],
}
KEYMAPS = {
    # Command-B is Burin's assistant panel. Builds before the native window have
    # no shortcut for the file sidebar, so that toggle is invalid on them.
    "burin": {**COMMON, "sidebar": "cmd+ctrl+s", "assistant": "cmd+b", "terminal": "ctrl+`", "chat": "cmd+l", "chat_at": [0.86, 0.4],
              "chat_box": [0.85, 0.87],  # Clicked, as on some builds the shortcut leaves the keys elsewhere.
              "project_window": "first"},
    "vscode": {**COMMON, "sidebar": "cmd+b", "terminal": "ctrl+`"},
    "zed": {**COMMON, "sidebar": "cmd+option+b", "terminal": "ctrl+`", "trust": "ctrl+cmd+s"},
    "sublime": COMMON,
    # `welcome`: it starts with a small fixed window, so its launch time is the
    # time to that, and only the project's window takes the common size.
    # Its quick open ignores typed text, so files are opened through macOS.
    "codeedit": {**COMMON, "quick_open": None, "sidebar": "cmd+0", "terminal": "cmd+shift+y", "open_by_path": True,
                 "welcome": True},
    "xcode": {**COMMON, "palette": "cmd+shift+a", "quick_open": "cmd+shift+o", "sidebar": "cmd+0",
              "terminal": "cmd+shift+y", "pin_tab": "cmd+shift+p", "welcome": True},
    # A plain system text view, as the floor. Needs --in-place, and only the
    # launch, open, typing and scrolling scenarios mean anything for it.
    "textedit": {"save": "cmd+s", "editor_at": [0.45, 0.4], "no_project": True},
}
# A large file can repaint some 3 seconds after it first looks finished, so a
# shorter wait would record either time by chance.
OPEN_QUIET_MS = 4_000
PERSON_PAUSE = 2  # Seconds between two switches.
NO_REPLY = "the agent's reply never reached the conversation log"
TEXT_SCENARIOS = ["launch_warm", "idle_empty", "open_small", "open_large", "type_small", "type_large", "scroll_editor", "idle_loaded"]


# ---------------------------------------------------------------- statistics

def percentile(values, q):
    ordered = sorted(values)
    position = (len(ordered) - 1) * q
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def spread(name, values):
    if len(values) == 1:
        return {f"{name}_p50": values[0]}  # Three names for one reading would count it three times.
    return {f"{name}_p50": percentile(values, 0.5), f"{name}_p95": percentile(values, 0.95), f"{name}_worst": max(values)}


def frame_metrics(gaps, duration_ms):
    """Hitch time is how late each frame was, as Apple defines it, per second."""
    late = [max(0, round(gap / REFRESH_MS) - 1) for gap in gaps]
    return {
        "dropped_frames": sum(late),
        "hitch_ms_per_s": sum(late) * REFRESH_MS / (duration_ms / 1000),
        "frame_gap_worst": max(gaps),
        "gaps_over_100ms": sum(gap > 100 for gap in gaps),
    }


def bootstrap(deltas, rounds=10_000):
    rng = random.Random(1)
    means = sorted(statistics.fmean(rng.choices(deltas, k=len(deltas))) for _ in range(rounds))
    low, high = means[int(rounds * 0.025)], means[int(rounds * 0.975)]
    # A plain bootstrap interval is too narrow for a few pairs: comparing a build
    # with itself at 5 pairs flagged 19% of metrics, not 5%. Widen it by the
    # usual small-sample factor, Student's t over the normal, times n/(n-1).
    n, z = len(deltas), 1.96
    v = n - 1
    t = z + (z**3 + z) / (4 * v) + (5 * z**5 + 16 * z**3 + 3 * z) / (96 * v**2)
    center, wider = statistics.fmean(deltas), t / z * (n / v) ** 0.5
    return center + (low - center) * wider, center + (high - center) * wider


# ------------------------------------------------------------------- driver

class Invalid(Exception):
    """This measurement cannot be trusted. The message says why."""


class Driver:
    def __init__(self):
        source = HERE / "driver.swift"
        digest = hashlib.sha256(source.read_bytes()).hexdigest()[:12]
        self.binary = ROOT / "bin" / f"driver-{digest}"
        if not self.binary.exists():
            self.binary.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["xcrun", "swiftc", "-O", str(source), "-o", str(self.binary)], check=True)
        self.process = subprocess.Popen([str(self.binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def __call__(self, do, **command):
        self.process.stdin.write(json.dumps({"do": do, **command}) + "\n")
        self.process.stdin.flush()
        line = self.process.stdout.readline()
        if not line:
            raise Invalid("the driver exited")
        reply = json.loads(line)
        if not reply.get("ok"):
            raise Invalid(reply.get("error", "the driver gave no reason"))
        return reply

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=20)


def host_problems(state, needs_input=True):
    problems = []
    if not state["has_session"]:
        problems.append("no GUI session")
    if state["locked"]:
        problems.append("the screen is locked")
    if state["display_asleep"]:
        problems.append("the display is asleep")
    if needs_input and not state["screen_recording"]:
        problems.append("Screen Recording is not granted")
    if needs_input and not state["accessibility"]:
        problems.append("Accessibility is not granted")
    if not 59 <= state["refresh_hz"] <= 61:
        problems.append(f"the display refreshes at {state['refresh_hz']} Hz and frame timing here assumes 60")
    return problems + busy_problems()


def claim_screen(driver):
    """One run at a time, and never over a person. Returns why not, or None."""
    lock = open(ROOT / "screen.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return "another rig run is driving this screen"
    driver.lock = lock  # Held until the process exits.
    deadline = time.time() + 180
    while driver("host")["seconds_since_input"] < 60:
        if time.time() > deadline:
            return "someone is using this Mac"
        time.sleep(5)
    return None


def busy_problems():
    jobs = subprocess.run(["pgrep", "-f", "Runner.Worker"], capture_output=True, text=True).stdout.split()
    return [f"{len(jobs)} CI job(s) are running on this host"] if jobs else []


# ----------------------------------------------------------------- fixtures

def swift_source(lines, seed):
    rng, out = random.Random(seed), ["import Foundation", ""]
    index = 0
    while len(out) < lines:
        index += 1
        out += [
            f"/// Computes step {index} of the generated pipeline.",
            f"func step{seed}_{index}(_ input: [Int], label: String = \"step {index}\") -> Int {{",
            f"    let offset = {rng.randrange(1000)}  // tuned by hand",
            "    let total = input.reduce(0) { $0 + $1 &* offset }",
            f"    guard total != {rng.randrange(9000)} else {{ return label.count }}",
            "    return total % 7 == 0 ? total / 2 : total &+ offset",
            "}", "",
        ]
    return "\n".join(out[:lines]) + "\n"


def c_source(lines, seed):
    """The editor scenarios use C because every editor compared colors it unaided."""
    rng, out = random.Random(seed), ["#include <string.h>", ""]
    index = 0
    while len(out) < lines:
        index += 1
        out += [
            f"/* Computes step {index} of the generated pipeline. */",
            f"static int step{seed}_{index}(const int *input, int count, const char *label) {{",
            f"    int total = {rng.randrange(1000)};  // tuned by hand",
            "    for (int i = 0; i < count; i++) { total += input[i]; }",
            f"    if (total == {rng.randrange(9000)} || strcmp(label, \"step {index}\") == 0) {{ return count; }}",
            "    return total % 7 == 0 ? total / 2 : total + count;",
            "}", "",
        ]
    return "\n".join(out[:lines]) + "\n"


def helper_answer(request):
    """Answers the short questions Burin asks a model around a turn."""
    if '"deliverable"' in json.dumps(request.get("response_format")):
        return json.dumps({
            "deliverable": "answer", "requires_workspace_write": False, "forbids_workspace_write": False,
            "should_use_read_only_agent": True, "confidence": 0.99, "language": "en", "reasons": ["direct_reply"],
            "required_tool_directives": [], "execution_requirements": {"delegation": "unspecified", "parallelism": "unspecified"},
            "authors_tests": False, "needs_shell_or_network": False, "requests_command_execution": False,
            "requires_production_change": False, "skill_ids": []})
    return json.dumps({"verdict": "done", "detail": "The requested reply is present."})


def reply_text():
    """About 16 seconds of paragraphs, lists and code at the model's pace."""
    parts = []
    for section in range(45):
        parts.append(
            f"## Finding {section + 1}\n\nThe loader reads **every** file before it filters, so `open()` runs for "
            f"paths nobody asked for. Moving the filter ahead of the read removes {section * 3 + 5} calls.\n\n"
            f"- Affected module: `Module{section}`\n- Risk: low\n\n"
            f"```swift\nlet kept = paths.filter {{ $0.hasSuffix(\".swift\") }}\nfor path in kept {{ load(path, step: {section}) }}\n```\n"
        )
    return f"<user_response>{''.join(part + chr(10) for part in parts)}{REPLY_MARKER}\n</user_response><done>##DONE##</done>"


def make_fixture(root, file_count):
    """A Git project that is byte-identical every time it is generated."""
    if (root / ".complete").exists():
        return root
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    for index in range(file_count):
        folder = root / "Sources" / f"Module{index // 50:03d}"
        folder.mkdir(parents=True, exist_ok=True)
        (folder / f"File{index:05d}.swift").write_text(swift_source(40 + index % 160, index))
    (root / "small.c").write_text(c_source(200, 900_001))
    (root / "tracked.swift").write_text(swift_source(50_000, 900_002))
    row = ",".join(f'{{"id":{n},"name":"item {n}","tags":["alpha","beta"]}}' for n in range(100))
    longlines = "[\n" + ",\n".join(f"[{row}]" for _ in range(200)) + "\n]\n"

    git = ["git", "-c", "user.name=Perf Fixture", "-c", "user.email=perf@example.invalid", "-c", "commit.gpgsign=false"]
    for step in (["init", "-q"], ["add", "."], ["commit", "-qm", "fixture"]):
        subprocess.run(git + step, cwd=root, check=True)
    # These stay out of Git, so a slow or stuck Git call on a large file cannot
    # spill into the other scenarios. `large_tracked_edit` covers that case.
    (root / "large.c").write_text(c_source(50_000, 900_002))
    (root / "longlines.json").write_text(longlines)
    (root / ".complete").write_text("")
    return root


def nested_source():
    """300 symbols, five in each of 50 types, and the line each one is on."""
    out, symbols = ["import Foundation", ""], []
    for outer in range(1, 51):
        symbols.append((f"Part{outer}", len(out) + 1))
        out.append(f"struct Part{outer} {{")
        for inner in range(1, 6):
            symbols.append((f"step{outer}x{inner}", len(out) + 1))
            out += [f"    func step{outer}x{inner}() -> Int {{", f"        return {outer * inner}", "    }", ""]
        out += ["}", ""]
    return "\n".join(out) + "\n", symbols


def clone(source, target):
    """An APFS clone: instant, and its pages start out of the file cache."""
    shutil.rmtree(target, ignore_errors=True)
    target.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["cp", "-cR", str(source), str(target)], check=True)
    return target


def inserted_once(before, after, typed):
    """Whether `after` is `before` with `typed` put in at one place and no
    other change, as a file must be after typing there and saving."""
    at = after.find(typed)
    while at >= 0:
        if after[:at] + after[at + len(typed):] == before:
            return True
        at = after.find(typed, at + 1)
    return False


def prepare_burin_home(home, *projects):
    """First-run choices already made, so no card or wizard covers the window."""
    shutil.rmtree(home, ignore_errors=True)
    home.mkdir(parents=True)
    paths = [str(project.resolve()) for project in projects]
    stamp = "2026-01-01T00:00:00.000Z"
    (home / "workspace-trust.json").write_text(json.dumps({"version": 1, "entries": [{
        "id": "sha256:" + hashlib.sha256(path.encode()).hexdigest(), "path": path,
        "trustLevel": "trusted", "createdAt": stamp, "updatedAt": stamp} for path in paths]}))
    (home / "config.json").write_text(json.dumps(
        {"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": False},
         "modelSelection": {"provider": "ollama", "modelId": MODEL, "preference": "user"}}))
    (home / "config" / "burin").mkdir(parents=True)
    (home / "config" / "burin" / "wizard-completed").write_text(f"completed_at={stamp}\n")


def remember_projects(home, *projects):
    """Puts projects in Burin's Recent Projects menu, before a launch."""
    (home / "recent-projects.json").write_text(json.dumps([{"path": str(project.resolve()), "name": project.name, "lastOpened": "2026-01-01T00:00:00Z"} for project in projects]))


# -------------------------------------------------------------------- trial

class Trial:
    def __init__(self, driver, options, app, index, label):
        self.driver, self.options, self.index, self.label = driver, options, index, label
        self.is_burin = options.keymap == "burin"
        self.keys = options.keys
        self.work = ROOT / "work.noindex"  # Spotlight skips this suffix.
        self.app = Path(app).expanduser()
        if not options.in_place:
            self.app = clone(self.app, self.work / "app" / self.app.name)
        self.project = clone(options.project, self.work / "project")
        self.record = self.work / "main-thread.jsonl"
        self.scenarios = {}
        self.hues = self.title = None
        self.front = None  # The file the editor shows, when that is known.
        self.model = self.servers = self.opened_ns = None
        self.env = dict(options.env)
        if self.is_burin:
            home = self.work / "home"
            prepare_burin_home(home, self.project)
            # The last two keep the wizard marker and saved window state in there too.
            self.env.update({"BURIN_HOME": str(home), "XDG_CONFIG_HOME": str(home / "config"),
                             "CFFIXED_USER_HOME": str(home), "BURIN_SKIP_KEYCHAIN": "1", "BURIN_CACHE_DISABLE": "1"})
            # Placeholders: a real key must never be read.
            self.env.update({name: "perf-placeholder" for name in ("ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY", "AI_GATEWAY_API_KEY", "HARN_CLOUD_API_KEY")})
            # Only the streaming scenario's stand-in model ever listens here, so
            # no real local model can start during a run.
            self.env["OLLAMA_HOST"] = f"http://127.0.0.1:{MODEL_PORT}"
            self.env["BURIN_UI_TEST_MAIN_QUEUE_PROBE_PATH"] = str(self.record)
            self.env["BURIN_UI_TEST_MAIN_QUEUE_PROBE_CONTROL_MS"] = str(options.stall_ms)

    def launch(self, **extra):
        self.record.unlink(missing_ok=True)
        args = self.options.arg + extra.pop("args", [])
        if self.options.keymap not in ("vscode", "zed", "sublime"):
            # Those three read their own arguments: Sublime opens a file named YES.
            args = ["-ApplePersistenceIgnoreState", "YES"] + args
        if self.is_burin:
            args += ["-burin_hasCompletedOnboarding", "YES"]
            # Burin remembers which panels the last run left open.
            with open(self.app / "Contents/Info.plist", "rb") as info:
                domain = plistlib.load(info)["CFBundleIdentifier"]
            subprocess.run(["defaults", "write", domain, "burin_layoutPreference", "-data", json.dumps(PANELS).encode().hex()], check=True)
        env = {**self.env, **extra.pop("env", {})}
        launched = self.driver("launch", app=str(self.app), args=args, env=env, **extra)
        self.pid = launched["pid"]
        return launched

    def measure(self, name, body):
        """Run one scenario. Whatever goes wrong becomes its reason, not a gap."""
        if self.skips(name):
            return
        entry = {"status": "invalid", "reasons": [], "samples": {}, "metrics": {}}
        self.scenarios[name], self.now = entry, name
        try:
            before = None if name.startswith("launch") else self.driver("usage")
            result = body()
            start = result.pop("start_ns", None) or before["ns"]
            after = self.driver("usage")
            entry["samples"] = {key: value for key, value in result.items() if key.endswith("_ms") and isinstance(value, list)}
            entry["metrics"] = self.reduce(result, before, after)
            visible = result.get("window_ms") or result.get("first_ms")
            entry["metrics"].update(self.main_thread(start, after["ns"], visible if isinstance(visible, float) else None))
            if before:
                seconds = (after["ns"] - before["ns"]) / 1e9
                other = (after["other_cpu_s"] - before["other_cpu_s"]) / seconds
                entry["other_cpu_cores"] = other
                if other > self.options.max_other_cpu:
                    entry["reasons"].append(f"other processes used {other:.1f} CPU cores")
                    entry["busiest"] = subprocess.run(["ps", "-Aro", "pcpu=,comm="], capture_output=True, text=True).stdout.splitlines()[:6]
        except Invalid as problem:
            entry["reasons"].append(str(problem))
        except KeyError as missing:
            entry["reasons"].append(f"no {missing} shortcut in the {self.options.keymap} keymap")
        entry["reasons"] += busy_problems()
        if self.options.no_input:
            entry["reasons"] += [p for p in host_problems(self.driver("host"), needs_input=False) if p not in entry["reasons"]]
        entry["status"] = "invalid" if entry["reasons"] else "valid"
        if self.index == 1 and not self.options.no_input:
            self.picture(name)
        print(f"  trial {self.index} {name}: {entry['status']} {'; '.join(entry['reasons'])}", file=sys.stderr, flush=True)

    def picture(self, name):
        """What the capture saw last, for a person to check the scenario against."""
        try:
            self.driver("png", path=str(self.options.out / f"{self.label}-{name}.png"))
        except Invalid as problem:
            print(f"  no picture of {name}: {problem}", file=sys.stderr)

    @staticmethod
    def reduce(result, before, after):
        metrics = {}
        for key, value in result.items():
            if key in ("gaps_ms", "duration_ms"):
                continue
            if key.endswith("_ms"):
                metrics.update(spread(key[:-3], value if isinstance(value, list) else [value]))
            elif key in ("idle_cpu_percent", "idle_wakeups_per_s", "stuck_git_calls", "agent_replied", "background_cpu_s", "footprint_closed_mb", "footprint_after_60s_mb") or key.endswith(("_line", "_lines")):
                metrics[key] = value
        if "gaps_ms" in result:
            metrics.update(frame_metrics(result["gaps_ms"], result["duration_ms"]))
        if before:
            metrics["cpu_s"] = after["cpu_s"] - before["cpu_s"]
        metrics["footprint_mb"] = after["footprint_mb"]
        return metrics

    def main_thread(self, start, end, visible_ms):
        """What the app recorded about itself. Only Burin has this layer."""
        if not self.is_burin:
            return {}
        time.sleep(0.4)  # The recorder writes within 250 ms.
        lines = self.record.read_text().splitlines() if self.record.exists() else []
        records = [json.loads(line) for line in lines]
        if not any(record["kind"] == "start" for record in records):
            return {}  # Built before MainThreadPerfRecorder. `compare` lists these metrics as not measured.
        records = [record for record in records if start <= record["ns"] <= end]
        busy = [record for record in records if record["kind"] == "busy"]
        lengths = [record["ms"] for record in busy]
        metrics = {
            "main_stalls_16ms": sum(length > REFRESH_MS for length in lengths),
            "main_stalls_100ms": sum(length > 100 for length in lengths),
            "main_busy_worst": max(lengths, default=0),
            "main_busy_total": sum(lengths),
        }
        waits = [record["ms"] for record in records if record["kind"] == "input"]
        if waits:
            metrics["input_wait_p95"] = percentile(waits, 0.95)
        for name in {record["name"] for record in records if record["kind"] == "span"}:
            metrics[f"span_{name}_p95"] = percentile([r["ms"] for r in records if r["name"] == name], 0.95)
        if visible_ms is not None:
            # Interactive: visible, then 500 ms with no main-thread task over 50 ms.
            ready = start + visible_ms * 1e6
            for record in busy:
                if record["ms"] < 50 or record["ns"] + record["ms"] * 1e6 < ready:
                    continue
                if record["ns"] - ready > 500e6:
                    break
                ready = record["ns"] + record["ms"] * 1e6
            metrics["interactive"] = (ready - start) / 1e6
        return metrics

    # Scenarios ------------------------------------------------------------

    def repeat(self, count, open_key, close="escape", **options):
        if not self.keys.get(open_key):
            raise Invalid(f"unsupported: the {self.options.keymap} keymap has no {open_key} key")
        first, settle = [], []
        for _ in range(count):
            shown = self.driver("act", key=self.keys[open_key], **options)
            first.append(shown["first_ms"])
            settle.append(shown["settle_ms"])
            if close:
                # Measured too: a close that did nothing would leave the next
                # press closing what it was meant to open.
                try:
                    self.driver("act", key=close, min_area=options.get("min_area", 0.01), timeout_ms=3_000)
                except Invalid:
                    if open_key != "settings":
                        raise
                    self.driver("act", key="cmd+w", min_area=0.01)  # Settings in a window of its own.
        return {"first_ms": first, "settle_ms": settle}

    def open_file(self, name, search=None, **options):
        """Through quick open, as a person would. Asking macOS to open the file
        instead makes Burin open another window."""
        if not (self.project / name).exists():
            raise Invalid(f"the project has no {name}")
        self.front = name
        if self.keys.get("no_project") or self.keys.get("open_by_path"):
            shown = self.driver("act", open=str(self.project / name), min_area=0.05, timeout_ms=30_000, **options)
            if self.keys.get("no_project"):
                # Each file has a window of its own, which starts out small.
                self.driver("single", keep="front")
                self.driver("frame", size=WINDOW)
        else:
            self.driver("act", key=self.keys["quick_open"], min_area=0.02)
            self.driver("act", text=search or name, measure=False)
            shown = self.driver("act", key="return", min_area=0.05, timeout_ms=30_000, **options)
        self.in_front(name)
        return shown

    def in_front(self, *names):
        """Which of these files the editor shows, read from its text. A tab or
        title can change before the text does, so they count only for an app
        that keeps its text to itself."""
        deadline = time.time() + 5
        while True:
            text = self.driver("text_at", at=self.keys["editor_at"]).get("text")
            title = Path(self.driver("title").get("title") or "").name if not text else ""
            for name in names:
                with open(self.project / name) as file:
                    start = file.read(200)
                if text == start or (not text and Path(name).name in title):
                    return name
            if time.time() > deadline:
                shows = f"the editor's text starts {text[:60]!r}" if text else f"the app gives no editor text, and its title is {title!r}"
                raise Invalid(f"could not confirm that {' or '.join(names)} is in front: {shows}")
            time.sleep(0.1)

    def switch_tabs(self):
        """Each direction on its own: to a large file and to a small one cost
        very different amounts, and a median over both describes neither."""
        if not self.keys.get("next_tab"):
            raise Invalid(f"unsupported: the {self.options.keymap} keymap has no next_tab key")
        listing = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True).stdout
        self.servers = sorted({Path(line).name for line in listing.splitlines()} & {"clangd", "sourcekit-lsp"})
        files, times = ("small.c", "large.c"), {}
        front = self.in_front(*files)
        if "no_sidebar" not in self.now:
            self.check_panels()
        for _ in range(8):
            shown = self.driver("act", key=self.keys["next_tab"], min_area=0.02, text_area=EDITOR_TEXT)
            before, front = front, self.in_front(*files)
            if front == before:
                raise Invalid(f"{front} was still in front after the next-tab key")
            for key, value in shown.items():
                if key.endswith("_ms"):
                    times.setdefault(f"to_{front[:-2]}_{key}", []).append(value)
        return times

    def switch_small(self):
        """The headline switch: between two small files, after a pause like a
        person's. Right after other work the processor still runs fast, and a
        large file leaves work behind, so neither stands for everyday use."""
        if not self.keys.get("next_tab"):
            raise Invalid(f"unsupported: the {self.options.keymap} keymap has no next_tab key")
        files, times = ("second.c", "small.c"), {}
        for name in files:
            self.open_file(name, quiet_ms=OPEN_QUIET_MS)
        front = files[1]
        for _ in range(16):
            time.sleep(PERSON_PAUSE)
            shown = self.driver("act", key=self.keys["next_tab"], min_area=0.02, text_area=EDITOR_TEXT)
            before, front = front, self.in_front(*files)
            if front == before:
                raise Invalid(f"{front} was still in front after the next-tab key")
            for key, value in shown.items():
                if key.endswith("_ms"):
                    times.setdefault(key, []).append(value)
        return times

    def switch_tabs_no_sidebar(self):
        """Without the file tree and the symbol outline below it."""
        self.driver("act", key=self.keys["sidebar"], min_area=0.05)
        try:
            return self.switch_tabs()
        finally:
            self.driver("act", key=self.keys["sidebar"], min_area=0.05)

    def open_project(self):
        self.opened_ns = self.driver("usage")["ns"]
        shown = self.driver("act", open=str(self.project), min_area=0.02, timeout_ms=60_000)
        self.extra_windows = self.driver("single", keep=self.keys.get("project_window", "front"))["closed"]
        if self.keys.get("trust"):
            self.driver("act", key=self.keys["trust"], measure=False)
        return shown

    def background(self):
        """Work the app does on its own after a project opens."""
        start = before = self.driver("usage")
        calm = 0
        while calm < 3:
            time.sleep(1)
            now = self.driver("usage")
            busy = (now["cpu_s"] - before["cpu_s"]) / ((now["ns"] - before["ns"]) / 1e9)
            calm, before = calm + 1 if busy < 0.2 else 0, now
            if now["ns"] - start["ns"] > 400e9:
                raise Invalid(f"the app was still using {busy:.1f} CPU cores 400 seconds after the project opened")
        return {"until_calm_ms": (before["ns"] - start["ns"]) / 1e6 - 3_000}

    def background_typing(self):
        """How long a big project keeps the app busy, and how typing feels
        meanwhile. Typing happens in every third look, so it adds little work."""
        start = self.driver("usage")
        looks, calm_since, busy_keys = 0, None, []
        while True:
            looks += 1
            before = self.driver("usage")
            time.sleep(3)
            now = self.driver("usage")
            cores = (now["cpu_s"] - before["cpu_s"]) / ((now["ns"] - before["ns"]) / 1e9)
            print(f"    {(before['ns'] - self.opened_ns) / 1e9:.0f} s after opening: {cores:.2f} cores", file=sys.stderr, flush=True)
            if cores < 0.2:
                if calm_since:
                    break
                calm_since = before
                continue
            calm_since = None
            if now["ns"] - self.opened_ns > 600e9:
                raise Invalid(f"the app was still using {cores:.1f} CPU cores 600 seconds after the project opened")
            if looks % 3 == 1:
                self.evidence(f"busy-processes-{looks}", "ps", "-Aro", "pcpu,time,pid,ppid,comm")
                self.evidence(f"busy-sample-{looks}", "sample", str(self.pid), "4")
                busy_keys += self.typing("small.c", 8)["key_to_screen_ms"]
                time.sleep(2)  # The save's own work is not the project's.
        if not busy_keys:
            raise Invalid("the app was calm before anything could be typed")
        return {"until_calm_ms": (calm_since["ns"] - self.opened_ns) / 1e6, "background_cpu_s": calm_since["cpu_s"] - start["cpu_s"],
                "busy_key_to_screen_ms": busy_keys, "calm_key_to_screen_ms": self.typing("small.c", 8)["key_to_screen_ms"]}

    def check_panels(self):
        """The file sidebar, outline, assistant and terminal each change what a
        key or a repaint costs, so all four have to be showing."""
        if not self.is_burin or self.options.any_panels:
            return
        text = self.driver("view", at=self.keys["editor_at"])
        outline = self.driver("edges", area=OUTLINE_ROWS)["edges"]
        shown = {"file sidebar": text["left"] > 0.1, "assistant": text["right"] < 0.9, "terminal": text["bottom"] < 0.85, "outline": outline > 1_000}
        hidden = [name for name, seen in shown.items() if not seen]
        if hidden:
            raise Invalid(f"not showing: {', '.join(hidden)} (text spans {text['left']:.2f} to {text['right']:.2f} across and ends at "
                          f"{text['bottom']:.2f}; {outline} edges in the outline)")

    def line_at(self, number):
        """Where a line of the open file is. Bars above the editor differ in
        height between builds, and the same point would be another line."""
        x, y = self.keys["editor_at"]
        seen = self.driver("view", at=[x, y])
        if seen["first"] != 0:
            raise Invalid("the file is not at its top")
        return [x, seen["top"] + (LINE_HEIGHT * (number - 0.5) + EDITOR_INSET) / WINDOW[1]]

    def typing(self, name, count=30):
        path = self.project / name
        if self.front != name:
            self.open_file(name)
        self.in_front(name)
        self.check_panels()
        at = self.line_at(17) if self.is_burin else self.keys["editor_at"]
        self.place_caret(at)
        rng, original = random.Random(self.index), path.read_text()
        letters = [rng.choice("bcdfghjkmnpqrstvwxz") for _ in range(count)]
        samples = self.driver("type", keys=letters, at=at)["samples_ms"]
        self.driver("act", key="escape", measure=False)  # A completion list left open would take later keys.
        self.driver("act", key=self.keys["save"], measure=False)
        deadline = time.time() + 5
        while "".join(letters) not in path.read_text():
            if time.time() > deadline:
                raise Invalid("the typed text never reached the file on disk")
            time.sleep(0.1)
        if path.read_text().rstrip().endswith("".join(letters)):
            raise Invalid("the text went to the end of the file, not to the line that was clicked")
        if self.is_burin and not inserted_once(original, path.read_text(), "".join(letters)):
            raise Invalid("the saved file is not the old file with only the typed letters added")
        samples += self.driver("type", keys=["delete"] * len(letters), at=at)["samples_ms"]
        self.driver("act", key="escape", measure=False)
        # Saved again, so closing the tab later does not raise a question.
        self.driver("act", key=self.keys["save"], measure=False)
        deadline = time.time() + 5
        while self.is_burin and path.read_text() != original:
            if time.time() > deadline:
                raise Invalid("the saved file differs from the old one after deleting everything that was typed")
            time.sleep(0.1)
        return {"key_to_screen_ms": samples}

    def evidence(self, tool, *command):
        """Keeps a system tool's report beside the results. Not a measurement."""
        done = subprocess.run(command, capture_output=True, text=True)
        path = self.options.out / f"{self.label}-{self.index}-{tool}.txt"
        path.write_text(done.stdout + done.stderr)
        if done.returncode:
            print(f"    {tool} failed; see {path}", file=sys.stderr)

    def close_tabs(self):
        for _ in range(3):  # small.c, large.c and longlines.json
            self.driver("act", key="cmd+w", min_area=0.005)
        closed = self.driver("usage")["footprint_mb"]
        time.sleep(60)
        return {"footprint_closed_mb": closed, "footprint_after_60s_mb": self.driver("usage")["footprint_mb"]}

    def place_caret(self, at):
        """Clicks until the caret is on the clicked line. In Burin the first click
        in a newly opened file only takes focus and leaves the caret at the end."""
        target = 60 + at[1] * WINDOW[1]
        for clicks in range(1, 5):
            self.driver("act", click=at, measure=False)
            time.sleep(0.7)  # Too far apart to be a double click.
            caret = self.driver("caret").get("caret_y")
            if caret is None and clicks >= 2:
                return  # This app does not say. The saved file is checked instead.
            # Always at least two, so builds with and without that bug get the same steps.
            if clicks >= 2 and caret is not None and abs(caret - target) <= 24:
                return
        raise Invalid(f"4 clicks did not put the caret on the clicked line (it is at y {caret:.0f}, not {target:.0f})")

    def first_click(self):
        """Where text goes in newly opened files after one click on line 17."""
        found = {}
        files = ["small.c", *(f"Sources/Module{n // 50:03d}/File{n:05d}.swift" for n in (99, 120, 140, 150)), "small.c"]
        for index, name in enumerate(files, 1):
            letters = "qzx" + "jkvwbn"[index - 1]
            self.open_file(name, search=name.rsplit("/")[-1].lower())
            caret = self.driver("caret").get("caret_y")
            self.driver("act", click=self.keys["editor_at"], measure=False)
            self.driver("act", text=letters, measure=False)
            self.driver("act", key="escape", measure=False)
            self.driver("act", key=self.keys["save"], measure=False)
            time.sleep(1)
            lines = (self.project / name).read_text().rstrip("\n").split("\n")
            at = [number for number, line in enumerate(lines, 1) if letters in line]
            # Line 0 means the text never reached the file.
            found[f"{index}_text_line"], found[f"{index}_file_lines"] = at[0] if at else 0, len(lines)
            print(f"    {name}: caret before the click at y {caret}, text on line {at} of {len(lines)}", file=sys.stderr)
            self.picture(f"first_click-{index}")
        return found

    def large_edit(self):
        """Edits a large file that is in Git, then asks the agent something. Git
        calls that hang take background threads until the agent cannot start."""
        typed = self.typing("tracked.swift", 12)
        time.sleep(5)
        listing = subprocess.run(["ps", "-axo", "command="], capture_output=True, text=True).stdout
        result = {**typed, "stuck_git_calls": sum("show HEAD:tracked.swift" in line for line in listing.splitlines())}
        try:
            self.start_reply()
            return {**result, "reply_ms": self.finish_reply()["reply_ms"], "agent_replied": 1}
        except Invalid as problem:
            if str(problem) != NO_REPLY:
                raise
            return {**result, "agent_replied": 0}
        finally:
            self.stop_model()

    def relaunch(self, *args, scroll_bars=("-AppleShowScrollBars", "Always")):
        """A fresh start with first-run state, for a closer look by name. The
        arguments hold for this launch only and change no saved setting."""
        self.driver("quit")
        prepare_burin_home(self.work / "home", self.project, self.work / "other-project")
        self.launch(args=[*scroll_bars, *args])
        self.driver("frame", size=WINDOW)
        self.open_project()
        self.driver("frame", size=WINDOW)
        self.background()

    def lines(self, name):
        """What the editor shows, as line numbers counted from 1."""
        text = (self.project / name).read_text()
        seen = self.driver("view", at=self.keys["editor_at"])
        if seen["length"] != len(text):
            raise Invalid(f"the editor holds {seen['length']} characters and {name} has {len(text)}")
        # `last` is one past the last character shown, often a line's newline.
        line = {key: text.count("\n", 0, max(0, seen[key] - (key == "last"))) + 1 for key in ("first", "last", "caret")}
        return {**seen, **line, "count": text.count("\n")}

    def open_ready(self):
        """Opening the large file as a person feels it: when its text shows, and
        when a letter typed right after that is in the file."""
        with open(self.project / "large.c") as file:
            first = file.readline().rstrip("\n")
        self.driver("act", key=self.keys["quick_open"], min_area=0.02)
        self.driver("act", text="large.c", measure=False)
        # Right of the first line's end, so the click lands after its last letter.
        return self.driver("ready", key="return", text_area=EDITOR_TEXT, at=[0.45, 0.117], first_line=first)

    def large_scroll(self):
        """Opens the 50,000-line file and drags to its end at once, then to the
        middle, then to the end again once the app is calm."""
        found, at = {}, self.keys["editor_at"]
        self.driver("act", key=self.keys["quick_open"], min_area=0.02)
        self.driver("act", text="large.c", measure=False)
        self.driver("record", path=str(self.options.out / f"{self.label}-{self.index}-large_scroll.mp4"))
        try:
            opened = self.driver("act", key="return", min_area=0.05, timeout_ms=30_000, settle=False)
            for step, to in (("end", 1), ("middle", 0.5), ("end_again", 1)):
                if step == "end_again":
                    self.background()
                moved = self.driver("drag_bar", at=at, to=to, watch_ms=3_000)
                then = self.lines("large.c")
                self.picture(f"large_scroll-{step}")
                time.sleep(5)
                now = self.lines("large.c")
                print(f"    {step}: {moved}, lines {then['first']}-{then['last']} then {now['first']}-{now['last']} of {now['count']}, "
                      f"scroll bar at {then['bar']:.4f} then {now['bar']:.4f}", file=sys.stderr)
                found.update({f"{step}_blank_ms": moved["blank_ms"], f"{step}_last_repaint_ms": moved["last_repaint_ms"],
                              f"{step}_drift_lines": abs(now["first"] - then["first"])})
                if to == 1:
                    found[f"{step}_missing_lines"] = max(0, now["count"] - now["last"])
        finally:
            self.driver("record")
        return {"first_ms": opened["first_ms"], **found}

    def resize_anchor(self):
        """Resizes with the caret near line 17 and the view near line 25,000."""
        self.open_file("large.c")
        self.place_caret(self.keys["editor_at"])
        self.driver("drag_bar", at=self.keys["editor_at"], to=0.5, watch_ms=1_000)
        self.background()
        start, found = self.lines("large.c"), {}
        if start["first"] - start["caret"] < 1_000:
            raise Invalid(f"the caret (line {start['caret']}) is not far from the view (line {start['first']})")

        def moved(step):
            time.sleep(2)
            now = self.lines("large.c")
            print(f"    {step}: top line {start['first']} then {now['first']}, caret line {now['caret']}", file=sys.stderr)
            self.picture(f"resize_anchor-{step}")
            found[f"{step}_top_moved_lines"] = abs(now["first"] - start["first"])
        self.driver("record", path=str(self.options.out / f"{self.label}-{self.index}-resize_anchor.mp4"))
        try:
            self.driver("motion", resize=True, points_per_s=600, duration_ms=3_000)
            moved("dragged")
            for step, size in (("narrow", [1_000, 900]), ("short", [1_440, 600]), ("restored", WINDOW)):
                self.driver("frame", size=size)
                moved(step)
        finally:
            self.driver("record")
        return found

    def gutter_looks(self, scheme):
        """Full-resolution pictures for a person to judge, with the scroll bar shown."""
        self.open_file("small.c")
        for _ in range(2):
            self.driver("act", click=self.keys["editor_at"], measure=False)
            time.sleep(0.7)
        seen = self.lines("small.c")
        away, gutter = self.keys["chat_at"], [seen["left"] + 0.012, self.keys["editor_at"][1]]

        def picture(name):
            self.driver("sharp", path=str(self.options.out / f"{self.label}-gutter-{scheme}-{name}.png"))
        self.driver("hover", at=away)
        picture("away")
        self.driver("hover", at=gutter)
        picture("over")
        # Folding acts on a function's first line, and they start at 4, 12, 20...
        for _ in range((seen["caret"] - 4) % 8):
            self.driver("act", key="up", measure=False)
        self.driver("hover", at=away)
        self.driver("act", key="cmd+option+]", min_area=0.01)
        picture("folded-away")
        self.driver("hover", at=gutter)
        picture("folded-over")
        return {}

    def title_bar(self, scheme):
        """The icons over the file sidebar, compared with an approved picture
        after each thing that can redraw the title bar. There is one picture
        for each set of icons Burin has had; the nearest one counts."""
        approved = sorted(str(path) for path in HERE.glob(f"title-bar-{scheme}*.png"))
        differing, park = {}, self.keys["chat_at"]

        def check(step):
            self.driver("hover", at=park)
            time.sleep(1.5)
            stem = f"{self.label}-title-{scheme}-{len(differing) + 1}-{step.replace(' ', '-')}"
            seen = self.driver("matches", area=TITLE_ICONS, save=str(self.options.out / f"{stem}-icons.png"), approved=approved)
            self.driver("png", path=str(self.options.out / f"{stem}.png"))
            differing[step] = min(seen["differing"], default=None)
            print(f"    {scheme}, {step}: {differing[step]} points differ", file=sys.stderr, flush=True)
        check("launch")
        self.open_file("small.c")
        self.open_file("large.c", quiet_ms=OPEN_QUIET_MS)
        check("two files open")
        for _ in range(3):
            self.driver("act", key=self.keys["next_tab"], min_area=0.02)
        check("three tab switches")
        self.in_front("small.c")
        self.driver("act", click=self.line_at(17), measure=False)
        self.driver("act", text="qz", measure=False)
        self.driver("act", key="escape", measure=False)
        check("edit")
        self.driver("act", key=self.keys["save"], measure=False)
        for _ in range(2):
            self.driver("act", key=self.keys["sidebar"], min_area=0.02)
        check("sidebar hidden and shown")
        self.driver("act", key=self.keys["next_tab"], min_area=0.02)
        check("tab switch after that")
        for _ in range(2):
            self.driver("act", key="cmd+ctrl+f", measure=False)
            time.sleep(2)
        check("full screen in and out")
        if None in differing.values():
            raise Invalid(f"no approved picture: look at the saved ones, then copy a good one to title-bar-{scheme}.png")
        wrong = [f"{step} ({count} points)" for step, count in differing.items() if count > TITLE_TOLERANCE]
        if wrong:
            raise Invalid(f"the title bar differs from every approved picture after: {', '.join(wrong)}")
        return {}

    def second_window(self):
        """Another folder opened while a project is open must show in its own
        window. By name only: Burin 0.2.16 leaves that window on its welcome
        screen."""
        other = self.work / "other-project"
        other.mkdir(exist_ok=True)
        (other / "notes.txt").write_text("A second window.\n")
        self.driver("act", open=str(other), min_area=0.02, timeout_ms=60_000)
        time.sleep(10)
        self.driver("png", path=str(self.options.out / f"{self.label}-second-window.png"))
        if not self.driver("labelled", prefix="notes.txt")["found"]:
            raise Invalid("the second window does not show the folder it was asked to open")
        return {}

    def choose_folder(self):
        """File > Open for a second folder: one dialog, and then the window in
        front shows that folder."""
        other = self.work / "other-project"
        other.mkdir(exist_ok=True)
        (other / "notes.txt").write_text("A second window.\n")
        self.driver("act", key="cmd+o", measure=False)
        time.sleep(2)
        if self.driver("dialogs")["dialogs"] != 1:
            raise Invalid("File > Open did not show exactly one dialog")
        self.driver("act", key="cmd+shift+g", measure=False)
        time.sleep(1)
        self.driver("act", text=str(other).lower(), measure=False)  # The driver types no capitals.
        time.sleep(1)
        for _ in range(2):  # The path, then the dialog.
            self.driver("act", key="return", measure=False)
            time.sleep(1)
        time.sleep(5)
        self.driver("png", path=str(self.options.out / f"{self.label}-{self.now}.png"))
        asked_again = self.driver("dialogs")["dialogs"]
        if asked_again:
            self.driver("act", key="escape", measure=False)
            time.sleep(5)
        shown = self.driver("labelled", prefix="notes.txt")["found"]
        wrong = ["it asked for a folder a second time"] * bool(asked_again) + ["the window in front does not show the folder"] * (not shown)
        if wrong:
            raise Invalid(f"after File > Open, {' and '.join(wrong)}")
        return {}

    def open_folder_after_close(self):
        """A closed window must not answer File > Open."""
        if not self.extra_windows:
            raise Invalid("no window was closed first, so this would prove nothing")
        return self.choose_folder()

    def open_folder_two_windows(self):
        """With two windows open, only the one in front may answer File > Open."""
        self.driver("quit")
        prepare_burin_home(self.work / "home", self.project, self.work / "other-project")
        self.launch()
        self.driver("frame", size=WINDOW)
        self.driver("act", open=str(self.project), min_area=0.02, timeout_ms=60_000)
        time.sleep(10)
        if self.driver("dialogs")["windows"] != 2:
            raise Invalid("there are not two windows, so this would prove nothing")
        return self.choose_folder()

    def undo_word(self):
        """One undo takes back a whole typed word and puts the caret where the
        word was; one redo brings it back. Judged by the saved file."""
        word, wrong = "zqxword", []
        for name in ("small.c", "large.c"):
            path, original = self.project / name, (self.project / name).read_text()
            self.open_file(name, quiet_ms=OPEN_QUIET_MS)
            at = self.line_at(17)
            self.place_caret(at)
            start = self.driver("view", at=at)["caret"]
            typed = original[:start] + word + original[start:]
            self.driver("act", text=word, measure=False)
            for step, key, text, caret in (("typing", "escape", typed, start + len(word)), ("one undo", "cmd+z", original, start),
                                           ("one redo", "cmd+shift+z", typed, start + len(word))):
                self.driver("act", key=key, measure=False)
                time.sleep(1)
                found = self.driver("view", at=at)["caret"]
                self.driver("png", path=str(self.options.out / f"{self.label}-undo-{name}-{step.replace(' ', '-')}.png"))
                self.driver("act", key=self.keys["save"], measure=False)
                deadline = time.time() + 5
                while path.read_text() != text and time.time() < deadline:
                    time.sleep(0.1)
                right = path.read_text() == text
                print(f"    {name}, {step}: file {'right' if right else 'WRONG'}, caret {found - start} characters from where the word starts", file=sys.stderr, flush=True)
                if not right:
                    wrong.append(f"{name}: the file is wrong after {step}")
                if found != caret:
                    wrong.append(f"{name}: the caret is {found - caret} characters off after {step}")
                if step == "typing" and not right:
                    break  # Nothing after this would mean anything.
            for _ in word:
                self.driver("act", key="delete", measure=False)
            self.driver("act", key="escape", measure=False)  # A completion list left open would cover the next file.
            self.driver("act", key=self.keys["save"], measure=False)
        if wrong:
            raise Invalid("; ".join(wrong))
        return {}

    # Crash recovery. Two small projects, whose files have different names, so
    # that a text offered for the wrong project shows.
    PROMPT = "Recover unsaved changes?"
    COPY_INTERVAL = 5  # Seconds; the shortest Burin offers.

    def crash_recovery(self):
        """Kills Burin with unsaved text in two windows, and checks what each
        project offers, what restoring gives, and that no project is written to."""
        self.wrong, self.project_before = [], self.project
        one, two = (self.work / f"recovery-{name}" for name in ("one", "two"))
        try:
            self.recover_two_projects(one, two)
            self.recover_in_two_windows(one)
        finally:
            self.project = self.project_before
        if self.wrong:
            raise Invalid("; ".join(self.wrong))
        return {}

    def recovery_folders(self, *folders):
        self.driver("quit")
        for number, folder in enumerate(folders):
            shutil.rmtree(folder, ignore_errors=True)
            folder.mkdir()
            (folder / f"{folder.name[9:]}.c").write_text(c_source(60, 900_010 + number))
            (folder / f"other-{folder.name[9:]}.txt").write_text(f"The other file of {folder.name}.\n")
        prepare_burin_home(self.work / "home", *folders)
        return {folder: self.contents(folder) for folder in folders}

    @staticmethod
    def contents(folder):
        return {str(path.relative_to(folder)): path.read_text(errors="replace") if path.is_file() else None for path in sorted(folder.rglob("*"))}

    def note(self, right, what, detail=""):
        print(f"    {'right' if right else 'WRONG'}: {what}{': ' + str(detail) if detail and not right else ''}", file=sys.stderr, flush=True)
        if not right:
            self.wrong.append(what + (f" ({detail})" if detail else ""))
        return right

    def recovery_picture(self, name):
        self.driver("png", path=str(self.options.out / f"{self.label}-recovery-{name}.png"))

    def launch_for_recovery(self):
        self.driver("quit")
        self.launch(args=["-burin_autoSaveInterval", str(self.COPY_INTERVAL)])
        self.driver("frame", size=WINDOW)

    def shows(self, folder):
        return bool(self.driver("labelled", prefix=f"other-{folder.name[9:]}.txt")["found"])

    def answer_open_panel(self, folder):
        self.driver("act", key="cmd+shift+g", measure=False)
        time.sleep(1)
        self.driver("act", text=str(folder).lower(), measure=False)
        time.sleep(1)
        for _ in range(2):  # The path, then the dialog.
            self.driver("act", key="return", measure=False)
            time.sleep(1)
        time.sleep(3)

    def open_two_windows(self, first, second):
        """One window on each folder. Some builds ask both windows for a folder,
        so if answering the first question does not do it, the second is tried."""
        for answer in (1, 2):
            self.launch_for_recovery()
            self.driver("act", open=str(first), min_area=0.02, timeout_ms=60_000)
            time.sleep(8)
            if self.driver("dialogs")["windows"] != 2:
                raise Invalid("opening a folder did not leave two windows, so nothing was tested")
            if self.shows(first):
                self.driver("raise", index=1)  # The empty one.
            self.driver("frame", size=WINDOW)
            self.driver("act", key="cmd+o", measure=False)
            time.sleep(2)
            for question in (1, 2):
                if not self.driver("dialogs")["dialogs"]:
                    break
                if question == answer:
                    self.answer_open_panel(second)
                else:
                    self.driver("act", key="escape", measure=False)
                    time.sleep(2)
            time.sleep(5)
            seen = []
            for _ in range(2):
                seen.append({folder for folder in (first, second) if self.shows(folder)})
                self.driver("raise", index=1)
            if first != second and sorted(map(len, seen)) == [1, 1] and seen[0] != seen[1] or first == second and all(seen):
                return
        self.recovery_picture("setup")
        raise Invalid("could not get one window on each folder, so nothing was tested")

    def to_window(self, folder):
        for _ in range(2):
            if self.shows(folder):
                self.driver("frame", size=WINDOW)
                self.project = folder
                return
            self.driver("raise", index=1)
        raise Invalid(f"no window shows {folder.name}")

    def editor_text(self):
        self.driver("hover", at=self.keys["chat_at"])  # Or a tip about the code can lie where the text is read.
        return self.driver("text_at", at=self.keys["editor_at"], count=1_000_000).get("text")

    def still_edited(self, edited):
        """The edit is still there, once nothing lies over the editor."""
        if not self.alive():
            return False
        if self.question(1):  # Burin's known second request for a folder.
            print("      something still lies over the editor; pressing Escape", file=sys.stderr, flush=True)
            self.driver("act", key="escape", measure=False)
            time.sleep(1)
        return self.editor_text() == edited

    FIRST_LINE = [0.3, 0.088]  # A new file has only this, and a click below it does not reach the editor.

    def leave_unsaved(self, folder, word):
        """Unsaved text in a file and in an untitled one; returns both texts."""
        name = f"{folder.name[9:]}.c"
        self.open_file(name, quiet_ms=1_000)
        self.place_caret(self.line_at(17))
        self.driver("act", text=word, measure=False)
        self.driver("act", key="escape", measure=False)
        edited = self.editor_text()
        if not inserted_once((folder / name).read_text(), edited or "", word):
            raise Invalid("the text typed into the file is not in the editor, so nothing was tested")
        self.driver("menu", title="New File")  # Command-N opens a window instead: two menu items have it.
        time.sleep(1)
        self.driver("act", click=self.FIRST_LINE, measure=False)
        self.driver("act", text="untitled" + word, measure=False)
        self.driver("act", key="escape", measure=False)
        if self.editor_text() != "untitled" + word:
            raise Invalid(f"the untitled file holds {(self.editor_text() or '')[:60]!r}, not what was typed")
        return {name: edited, "Untitled": "untitled" + word}

    def crash_now(self, what):
        time.sleep(self.COPY_INTERVAL + 3)
        self.recovery_picture(f"{what}-before-the-kill")
        self.driver("crash")
        copies = sorted((self.work / "home" / "recovery").rglob("*.burin-unsaved"))
        print(f"    {len(copies)} copies in Burin's own folder after the kill", file=sys.stderr, flush=True)

    def offered(self, seconds=20):
        """The rows of the recovery prompt in the front window; None without one."""
        deadline = time.time() + seconds
        while time.time() < deadline:
            labels = [item["label"] for item in self.driver("labelled", prefix="", sheet=True)["found"]]
            if self.PROMPT in labels:
                # A row's label is its name, its place and any warning.
                return sorted({label for label in labels if re.match(r"(Untitled[^ ,]*|[\w-]+\.(c|txt)), ", label)})
            time.sleep(0.5)
        return None

    def open_texts(self):
        """The whole text of every open tab."""
        texts = []
        for _ in range(6):
            time.sleep(1)
            texts.append(self.editor_text())
            self.driver("act", key=self.keys["next_tab"], measure=False)
        return texts

    def recover_two_projects(self, one, two):
        before = self.recovery_folders(one, two)
        self.open_two_windows(one, two)
        typed = {}
        for folder, word in ((one, "zqalpha"), (two, "zqbravo")):
            self.to_window(folder)
            typed[folder] = self.leave_unsaved(folder, word)
        self.open_file("other-two.txt", quiet_ms=1_000)  # In the second window.
        self.crash_now("two-projects")
        for folder in (one, two):
            self.note(self.contents(folder) == before[folder], f"nothing was written in {folder.name} before the kill",
                      sorted(set(self.contents(folder)) ^ set(before[folder])) or "a file changed")
        newer = before[two]["two.c"] + "/* Newer, from outside. */\n"
        (two / "two.c").write_text(newer)
        before[two]["two.c"] = newer
        for folder in (one, two):
            self.project = folder
            self.launch_for_recovery()
            self.open_project()
            self.driver("frame", size=WINDOW)
            rows = self.offered()
            self.recovery_picture(f"{folder.name}-prompt")
            if not self.note(rows is not None, f"{folder.name} offers its unsaved text"):
                continue
            names = sorted(row.split(",")[0] for row in rows)
            self.note(names == sorted(typed[folder]), f"{folder.name} offers exactly its own two texts", names)
            warned = [row.split(",")[0] for row in rows if "has changed since" in row]
            self.note(warned == (["two.c"] if folder == two else []), f"{folder.name} says which file changed on disk", warned)
            self.driver("act", key="return", measure=False)
            time.sleep(3)
            texts = self.open_texts()
            self.recovery_picture(f"{folder.name}-restored")
            for name, text in typed[folder].items():
                self.note(text in texts, f"{folder.name}: {name} has the typed text again")
            if folder == two and typed[two]["two.c"] in texts:
                self.driver("act", key=self.keys["next_tab"], measure=False)
                for _ in range(6):
                    time.sleep(1)
                    if self.editor_text() == typed[two]["two.c"]:
                        break
                    self.driver("act", key=self.keys["next_tab"], measure=False)
                self.driver("act", click=self.keys["editor_at"], measure=False)
                self.driver("act", key="cmd+z", measure=False)
                time.sleep(1)
                self.note(self.editor_text() == newer, "Undo after restoring brings back the newer text")
            self.note(self.contents(folder) == before[folder], f"nothing was written in {folder.name} while restoring",
                      sorted(set(self.contents(folder)) ^ set(before[folder])) or "a file changed")

    def recover_in_two_windows(self, one):
        before = self.recovery_folders(one)
        self.open_two_windows(one, one)
        self.to_window(one)
        self.leave_unsaved(one, "zqcharlie")
        self.crash_now("one-project")
        self.open_two_windows(one, one)
        prompts = []
        for _ in range(2):
            prompts.append(self.offered(5) is not None)
            self.driver("raise", index=1)
        if not self.note(all(prompts), "both windows on one project offer the text", prompts):
            return
        self.driver("act", key="return", measure=False)
        time.sleep(3)
        self.driver("raise", index=1)
        self.recovery_picture("other-window-after-the-answer")
        self.note(self.offered(2) is None, "answering in one window closes the prompt in the other")
        self.note(self.contents(one) == before[one], "nothing was written in the project with two windows",
                  sorted(set(self.contents(one)) ^ set(before[one])) or "a file changed")

    LIST_AT = [0.45, 0.4]  # Under the list that "mal" on line 17 brings up, and in the text when there is none.

    def list_is_open(self):
        return not self.driver("text_at", at=self.LIST_AT).get("text")

    def each_way_to_large(self, word):
        """From small.c, after typing `word` there, to large.c: by Command-P,
        by the next-tab key and by a click on its tab. Puts small.c back after."""
        for name in ("large.c", "small.c"):
            self.open_file(name, quiet_ms=OPEN_QUIET_MS)
        for way in ("Command-P", "the next-tab key", "a click on the tab"):
            self.driver("act", click=self.tab_of("small.c"), measure=False)
            self.in_front("small.c")
            self.place_caret(self.line_at(17))
            if word:
                self.driver("act", text=word, measure=False)
                time.sleep(3)
                if not self.list_is_open():
                    raise Invalid("no completion list came up, so nothing was tested")
            if way == "Command-P":
                self.open_file("large.c", quiet_ms=1_000)
            elif way == "the next-tab key":
                self.driver("act", key=self.keys["next_tab"], measure=False)
            else:
                self.driver("act", click=self.tab_of("large.c"), measure=False)
            time.sleep(3)
            yield way
            self.driver("act", key="escape", measure=False)
            self.driver("act", click=self.tab_of("small.c"), measure=False)
            self.place_caret(self.line_at(17))
            self.driver("act", key="escape", measure=False)
            for _ in word:
                self.driver("act", key="delete", measure=False)
            self.driver("act", key="escape", measure=False)
            self.driver("act", key=self.keys["save"], measure=False)

    def tab_of(self, name):
        """The middle of a file's tab."""
        # Above the editor, right of the file sidebar. The path bar is lower.
        boxes = [item["box"] for item in self.driver("labelled", prefix=name)["found"]
                 if item["box"] and item["box"][0] > 0.16 and item["box"][2] < 0.6 and (item["box"][1] + item["box"][3]) / 2 < 0.045]
        if not boxes:
            raise Invalid(f"no tab is labelled {name}")
        left, top, right, bottom = max(boxes, key=lambda box: box[2] - box[0])
        return [(left + right) / 2, (top + bottom) / 2]

    def whole_text(self):
        return self.driver("text_at", at=[0.45, 0.2], count=10_000_000).get("text") or ""

    def after_switch_keyboard(self):
        """What is typed right after a switch must land in the file it shows."""
        original, word, wrong = (self.project / "large.c").read_text(), "zqxword", []
        for way in self.each_way_to_large(""):
            if self.whole_text() != original:
                raise Invalid(f"large.c is not in front after {way}")
            self.driver("act", text=word, measure=False)
            time.sleep(1)
            self.driver("act", key="escape", measure=False)
            landed = inserted_once(original, self.whole_text(), word)
            print(f"    {way}: {'right' if landed else 'WRONG'}, keys go to {self.driver('focus')['role']}", file=sys.stderr, flush=True)
            if landed:
                for _ in word:
                    self.driver("act", key="delete", measure=False)
                self.driver("act", key="escape", measure=False)
                self.driver("act", key=self.keys["save"], measure=False)
            else:
                wrong.append(way)
        if wrong:
            raise Invalid(f"a word typed without a click did not land in the new file after {', '.join(wrong)}")
        return {}

    def after_switch_list(self):
        """No completion list of the last file may stay open over the next."""
        wrong = []
        original = (self.project / "large.c").read_text()
        for way in self.each_way_to_large("mal"):
            if self.whole_text() != original:
                raise Invalid(f"large.c is not in front after {way}")
            still = self.list_is_open()
            print(f"    {way}: {'WRONG, the list is still open' if still else 'right'}", file=sys.stderr, flush=True)
            if still:
                wrong.append(way)
        if wrong:
            raise Invalid(f"the last file's completion list stayed open after {', '.join(wrong)}")
        return {}

    # Leaving unsaved text by every way out of a window. Each answer is judged
    # by the file on disk and by whether the window, project and edit are left.
    DISCARD = "Don\u2019t Save"

    def unsaved_work(self, only=""):
        """`only` keeps the cases whose name begins with it."""
        self.wrong, self.project_before = [], self.project
        one, two = (self.work / f"recovery-{name}" for name in ("one", "two"))
        cases = [(f"{way}, {answer}", lambda way=way, answer=answer: self.leave_by(way, answer, one, two))
                 for way in ("close button", "Recent Projects", *(["File > Open"] if self.folder_dialog_starts(one) else [])) for answer in ("Cancel", self.DISCARD, "Save")]
        cases += [(f"quit, {answer}", lambda answer=answer: self.leave_by("quitting", answer, one, two)) for answer in ("Cancel", self.DISCARD, "Save")]
        cases += [(f"quit with two projects, {answer}", lambda answer=answer: self.quit_two_projects(answer, one, two)) for answer in ("Cancel", self.DISCARD, "Save All")]
        cases += [("one file in two windows", lambda: self.one_file_in_two_windows(one)), ("two new files, Save All", lambda: self.quit_with_new_files(one)),
                  ("two new files, Cancel", lambda: self.quit_with_new_files(one, "Cancel")), (f"two new files, {self.DISCARD}", lambda: self.quit_with_new_files(one, self.DISCARD)),
                  ("Command-W", lambda: self.command_w(one)), ("a folder that refuses a save", lambda: self.save_refused(one))]
        cases += [(f"{way} during a reply, {answer}", lambda way=way, answer=answer: self.close_during_reply(way, answer, one))
                  for way in ("close button", "Command-W") for answer in ("Cancel", "Stop Reply")]
        try:
            for name, case in [case for case in cases if case[0].startswith(only)]:
                print(f"   {name}", file=sys.stderr, flush=True)
                self.case, self.project = name, one
                try:
                    case()
                except Invalid as problem:  # The other cases still say something.
                    self.note(False, f"{name}: the check could not finish", problem)
                self.case_picture("end")
        finally:
            one.chmod(0o755) if one.exists() else None  # Or the next run could not clear the folder.
            self.project = self.project_before
        if self.wrong:
            raise Invalid("; ".join(self.wrong))
        return {}

    def folder_dialog_starts(self, one):
        """macOS at times cannot start its own folder dialog, in any build."""
        self.case = "File > Open"
        self.recovery_folders(one)
        self.launch_for_recovery()
        self.open_project()
        self.driver("act", key="cmd+o", measure=False)
        time.sleep(4)
        self.case_picture("dialog")
        failed = self.driver("labelled", prefix="The open file operation failed", dialog=True)["found"]
        if failed:
            print("   File > Open: NOT TESTED, macOS could not start its folder dialog", file=sys.stderr, flush=True)
        return not failed

    def case_picture(self, name):
        with contextlib.suppress(Invalid):
            self.driver("png", path=str(self.options.out / f"{self.label}-unsaved-{re.sub('[^a-z]+', '-', self.case.lower())}-{name}.png"))

    def alive(self):
        return self.driver("alive")["alive"]

    def question(self, seconds=4):
        """The words and the buttons of the question on screen; None without one."""
        deadline = time.time() + seconds
        while time.time() < deadline and self.alive():
            with contextlib.suppress(Invalid):
                found = self.driver("labelled", prefix="", dialog=True)["found"]
                words = " | ".join(item["label"] for item in found if item["role"] == "AXStaticText" and item["label"])
                if words:
                    return {"words": words, "buttons": [item["label"] for item in found if item["role"] == "AXButton" and item["label"]]}
            time.sleep(0.3)
        return None

    def asked(self, what, *names):
        """Whether a question came up that names these files."""
        asked = self.question()
        self.case_picture("question")
        if not self.note(asked is not None, f"{self.case}: {what} asks first"):
            return None
        print(f"      it says: {asked['words']!r}, buttons {asked['buttons']}", file=sys.stderr, flush=True)
        self.note(all(name in asked["words"] for name in names), f"{self.case}: the question names {' and '.join(names)}", repr(asked["words"][:90]))
        return asked

    def answer(self, button):
        with contextlib.suppress(Invalid):  # The app may quit before it replies.
            self.driver("labelled", prefix=button, label=button, action="AXPress", dialog=True)
        time.sleep(3)
        if button != "Cancel":
            self.note(self.question(1) is None, f"{self.case}: nothing is asked a second time")

    def edit(self, folder, word):
        """Types a word into the folder's C file; returns the edited text."""
        name = f"{folder.name[9:]}.c"
        self.open_file(name, quiet_ms=1_000)
        self.place_caret(self.line_at(17))
        self.driver("act", text=word, measure=False)
        self.driver("act", key="escape", measure=False)
        edited = self.editor_text()
        if not inserted_once((folder / name).read_text(), edited or "", word):
            raise Invalid("the typed text is not in the editor, so nothing was tested")
        return edited

    def close_window(self):
        with contextlib.suppress(Invalid):  # The window may be gone when the reply is due.
            self.driver("act", click=[0.012, 0.0215], measure=False)
        time.sleep(1)

    def on_disk(self, folder, text, what):
        name = f"{folder.name[9:]}.c"
        self.note((folder / name).read_text() == text, f"{self.case}: {what}")

    def leave_by(self, way, answer, one, two):
        self.recovery_folders(one, two)
        remember_projects(self.work / "home", one, two)
        original = (one / "one.c").read_text()
        self.launch_for_recovery()
        if way == "File > Open":  # In the first window: a window closed earlier would ask for a folder too.
            self.driver("menu", title=one.name)
            time.sleep(4)
        else:
            self.open_project()
        self.driver("frame", size=WINDOW)
        edited = self.edit(one, "zqalpha")
        self.on_disk(one, original, "the file is untouched while the edit is unsaved")
        if way == "close button":
            self.close_window()
        elif way == "quitting":
            self.quit_over_code()
        elif way == "Recent Projects":
            with contextlib.suppress(Invalid):
                self.driver("menu", title=two.name)
        else:
            self.driver("act", key="cmd+o", measure=False)
            time.sleep(2)
            self.case_picture("open-dialog")  # Reading the dialog instead keeps its Go to Folder field from opening.
            with contextlib.suppress(Invalid):
                self.answer_open_panel(two)
        if self.asked(way, "one.c"):
            self.on_disk(one, original, "the file is untouched while the question is open")
            self.answer(answer)
            if way == "File > Open" and self.question(1):
                self.case_picture("second-folder-dialog")
                print("      a second folder dialog came up; cancelling it", file=sys.stderr, flush=True)
                self.driver("act", key="escape", measure=False)
                time.sleep(2)
        self.on_disk(one, edited if answer == "Save" else original, f"the file {'has the edit' if answer == 'Save' else 'is unchanged'} afterwards")
        if answer == "Cancel":
            self.note(self.still_edited(edited), f"{self.case}: the window stays and still has the edit")
        elif way in ("close button", "quitting"):
            self.note(not self.alive(), f"{self.case}: Burin ends")
        else:
            self.note(self.alive() and self.shows(two) and not self.shows(one), f"{self.case}: the window shows the other project")
            self.note("zqalpha" not in (self.editor_text() or ""), f"{self.case}: the edited file has left the editor")

    def quit_two_projects(self, answer, one, two):
        self.recovery_folders(one, two)
        original = {folder: (folder / f"{folder.name[9:]}.c").read_text() for folder in (one, two)}
        self.open_two_windows(one, two)
        edited = {}
        for folder, word in ((one, "zqalpha"), (two, "zqbravo")):
            self.to_window(folder)
            edited[folder] = self.edit(folder, word)
        self.driver("act", key="cmd+m", measure=False)
        time.sleep(2)
        self.quit_over_code()
        if self.asked("quitting", "one.c", "two.c"):
            self.answer(answer)
        for folder in (one, two):
            self.on_disk(folder, edited[folder] if answer == "Save All" else original[folder],
                         f"{folder.name[9:]}.c {'has its edit' if answer == 'Save All' else 'is unchanged'} afterwards")
        if answer != "Cancel":
            self.note(not self.alive(), f"{self.case}: Burin ends")
            return
        seen = set()
        for _ in range(3):  # The minimised window comes back when it is raised.
            if self.alive():
                seen.add(self.editor_text())
                with contextlib.suppress(Invalid):
                    self.driver("raise", index=1)
                time.sleep(1)
        for folder in (one, two):
            self.note(edited[folder] in seen, f"{self.case}: the edit in {folder.name[9:]}.c is still open")

    def one_file_in_two_windows(self, one):
        self.recovery_folders(one)
        original = (one / "one.c").read_text()
        self.open_two_windows(one, one)
        self.edit(one, "zqalpha")
        self.driver("raise", index=1)
        self.driver("frame", size=WINDOW)
        # The editor shows the unsaved text, so `open_file`, which looks for the saved one, would not do.
        self.driver("act", key=self.keys["quick_open"], measure=False)
        self.driver("act", text="one.c", measure=False)
        self.driver("act", key="return", measure=False)
        time.sleep(3)
        if "zqalpha" not in (self.editor_text() or ""):
            raise Invalid("the second window does not show the unsaved text, so nothing was tested")
        self.close_window()
        self.note(self.question(3) is None, f"{self.case}: closing the first window asks nothing")
        self.driver("frame", size=WINDOW)
        self.close_window()
        if self.asked("closing the second window", "one.c"):
            self.answer(self.DISCARD)
        self.on_disk(one, original, "the file is unchanged afterwards")

    def tabs(self):
        """The files in the tab bar, from left to right, and the one shown."""
        found = [item for name in "abcde" for item in self.driver("labelled", prefix=f"tab-{name}.txt")["found"]
                 if item["box"] and item["box"][0] > 0.155 and item["box"][1] < 0.045]
        names = list(dict.fromkeys(re.match("tab-.[.]txt", item["label"])[0] for item in sorted(found, key=lambda item: item["box"][0])))
        text = self.driver("text_at", at=self.keys["editor_at"], count=40).get("text") or ""
        return names, (re.search("tab-.[.]txt", text) or [None])[0]

    def quit_after_tab_change(self, unsaved=""):
        """The tabs are as they were left, also when the last change came just
        before Command-Q. `unsaved` types a word first and answers Save."""
        one = self.work / "recovery-one"
        self.wrong, project_before, self.project = [], self.project, one
        try:
            for last, keys in (("opening a fourth file", ["return", "cmd+q"]), ("closing a tab", ["cmd+w", "cmd+q"])):
                self.case = f"quit after {last}"
                print(f"   {self.case}", file=sys.stderr, flush=True)
                self.recovery_folders(one)
                for name in "abcde":
                    (one / f"tab-{name}.txt").write_text(f"This is tab-{name}.txt.\n" + "A line of it.\n" * 40)
                self.launch_for_recovery()
                self.open_project()
                self.driver("frame", size=WINDOW)
                for name in "abc":
                    self.open_file(f"tab-{name}.txt", quiet_ms=800)
                if unsaved:
                    self.open_file("tab-a.txt", quiet_ms=800)
                    self.place_caret(self.line_at(17))
                    self.driver("act", text="zqalpha", measure=False)
                    self.driver("act", key="escape", measure=False)
                    self.open_file("tab-c.txt", quiet_ms=800)
                time.sleep(3)
                saved = self.tabs()
                if last == "opening a fourth file":
                    self.driver("act", key="cmd+w", measure=False)
                    self.driver("act", key="cmd+p", measure=False)
                    self.driver("act", text="tab-d.txt", measure=False)
                    time.sleep(0.5)
                with contextlib.suppress(Invalid):
                    self.driver("hover", at=self.keys["chat_at"])
                between = self.driver("keys", keys=keys, gap_ms=400)["between_ms"]
                if unsaved and self.asked("quitting", "tab-a.txt"):
                    self.answer("Save")
                deadline = time.time() + 15
                while self.alive() and time.time() < deadline:
                    time.sleep(0.1)
                self.note(not self.alive(), f"{self.case}: Burin ends")
                if unsaved:
                    self.note("zqalpha" in (one / "tab-a.txt").read_text(), f"{self.case}: the typed word is in the file")
                want = ["tab-a.txt", "tab-b.txt"] + (["tab-d.txt"] if last == "opening a fourth file" else [])
                self.launch_for_recovery()
                self.open_project()
                self.driver("frame", size=WINDOW)
                time.sleep(4)
                self.case_picture("reopened")
                names, shown = self.tabs()
                print(f"      tabs saved before: {saved}; Command-Q {between:.0f} ms after the change; reopened: {names}, showing {shown}", file=sys.stderr, flush=True)
                self.note(names == want, f"{self.case}: the tabs are as they were left", f"{names} and not {want}")
                self.note(shown == ("tab-d.txt" if last == "opening a fourth file" else shown and "tab-b.txt"), f"{self.case}: the same tab is selected", shown)
        finally:
            self.project = project_before
        if self.wrong:
            raise Invalid("; ".join(self.wrong))
        return {}

    def quit_over_code(self):
        """The pointer rests on the code, where the question will cover it: a
        fault there once ended the app before anyone could answer."""
        with contextlib.suppress(Invalid):
            self.driver("hover", at=[0.45, 0.5])
            self.driver("act", key="cmd+q", measure=False)

    def quit_with_new_files(self, one, answer="Save All"):
        self.recovery_folders(one)
        remember_projects(self.work / "home", one)
        before = self.contents(one)

        def own(names):  # Burin's own folders in the project don't count.
            return {name for name in names if not name.startswith((".burin", ".harn"))}
        self.launch_for_recovery()
        self.driver("menu", title=one.name)  # In the first window: a window closed earlier would get new files too.
        time.sleep(4)
        for word in ("zqfirst", "zqsecond"):
            self.driver("menu", title="New File")  # Command-N opens a window instead: two menu items have it.
            time.sleep(1)
            self.driver("act", click=self.FIRST_LINE, measure=False)
            self.driver("act", text=word, measure=False)
            self.driver("act", key="escape", measure=False)
            held = self.editor_text()
            time.sleep(1)
            self.case_picture(word)  # Also shows whether the tab has the unsaved mark.
            if held != word:
                raise Invalid(f"the new file holds {(held or '')[:60]!r} and not {word}, so nothing was tested")
        self.quit_over_code()
        if not self.asked("quitting", "Untitled"):
            return
        if answer != "Save All":
            self.answer(answer)
            added = own(self.contents(one)) - set(before)
            self.note(not added, f"{self.case}: no file was added to the project", added)
            self.note(self.alive() == (answer == "Cancel"), f"{self.case}: Burin {'stays open' if answer == 'Cancel' else 'ends'}")
            if answer == "Cancel" and self.alive():
                texts = self.open_texts()
                self.note({"zqfirst", "zqsecond"} <= set(texts), f"{self.case}: both new files still hold their text")
            return
        with contextlib.suppress(Invalid):
            self.driver("labelled", prefix="Save All", label="Save All", action="AXPress", dialog=True)
        time.sleep(3)
        self.case_picture("first-panel")
        # A name of its own, in the folder the panel offers.
        self.driver("act", key="cmd+a", measure=False)
        self.driver("act", text="kept.txt", measure=False)
        self.driver("act", key="return", measure=False)
        time.sleep(3)
        self.case_picture("second-panel")
        self.driver("act", key="escape", measure=False)
        time.sleep(3)
        added = sorted(own(self.contents(one)) - set(before))
        self.note(added == ["kept.txt"], f"{self.case}: only the first file was saved, in the project", added)
        if (one / "kept.txt").exists():
            self.note((one / "kept.txt").read_text().strip() in ("zqfirst", "zqsecond"), f"{self.case}: the saved file holds what was typed")
        self.note(self.alive(), f"{self.case}: Burin stays open when the second panel is cancelled")
        if self.alive():
            tabs = [item for item in self.driver("labelled", prefix="kept.txt")["found"] if item["box"] and item["box"][1] < 0.045]
            self.note(bool(tabs), f"{self.case}: the first tab has its new name")

    def command_w(self, one):
        self.recovery_folders(one)
        original = (one / "one.c").read_text()
        self.launch_for_recovery()
        self.open_project()
        self.driver("frame", size=WINDOW)
        self.open_file("other-one.txt", quiet_ms=1_000)
        edited = self.edit(one, "zqalpha")
        self.driver("act", key="cmd+w", measure=False)
        if self.asked("closing the tab", "one.c"):
            self.answer("Cancel")
            self.note(self.editor_text() == edited, f"{self.case}: Cancel keeps the tab and its edit")
            self.driver("act", key="cmd+w", measure=False)
            time.sleep(1)
            self.answer(self.DISCARD)
        self.on_disk(one, original, "the file is unchanged afterwards")
        for press in range(1, 5):  # The other tab, and then no tab at all.
            self.driver("act", key="cmd+w", measure=False)
            time.sleep(1)
        # Nothing is unsaved by now, so either end is fine; no question may come.
        self.note(self.question(2) is None, f"{self.case}: with nothing unsaved it asks nothing")
        print(f"      with no tab left, Burin {'keeps the window' if self.alive() else 'has closed the window'}", file=sys.stderr, flush=True)

    def save_refused(self, one):
        self.recovery_folders(one)
        original = (one / "one.c").read_text()
        self.launch_for_recovery()
        self.open_project()
        self.driver("frame", size=WINDOW)
        edited = self.edit(one, "zqalpha")
        one.chmod(0o555)  # Burin replaces a file when it saves, so it is the folder that has to refuse.
        self.close_window()
        if self.asked("close button", "one.c"):
            with contextlib.suppress(Invalid):
                self.driver("labelled", prefix="Save", label="Save", action="AXPress", dialog=True)
            time.sleep(3)
            self.case_picture("after-save")
            written = (one / "one.c").read_text() == edited
            print(f"      macOS {'let the write through' if written else 'refused the write'}; Burin {'is open' if self.alive() else 'has ended'}", file=sys.stderr, flush=True)
            said = self.question(1)
            if said:
                print(f"      it then says: {said['words']!r}, buttons {said['buttons']}", file=sys.stderr, flush=True)
                self.driver("act", key="return", measure=False)
                time.sleep(1)
            self.note((one / "one.c").read_text() == original, f"{self.case}: the file is unchanged")
            self.note(self.still_edited(edited), f"{self.case}: the window stays and still has the edit")
        one.chmod(0o755)

    def close_during_reply(self, way, answer, one):
        self.recovery_folders(one)
        self.launch_for_recovery()
        self.open_project()
        self.driver("frame", size=WINDOW)
        try:
            self.start_reply()
            if way == "close button":
                self.close_window()
            else:
                for _ in range(3):  # Until no tab is left.
                    if not [item for item in self.driver("labelled", prefix="other-one.txt")["found"] if item["box"] and item["box"][0] > 0.16 and item["box"][1] < 0.045]:
                        break
                    self.driver("act", key="cmd+w", measure=False)
                    time.sleep(0.5)
                if not self.alive():
                    raise Invalid("the window closed with its last tab, so nothing was tested")
                print(f"      Command-W stands for {self.driver('shortcut', letter='W')['items']}", file=sys.stderr, flush=True)
                with contextlib.suppress(Invalid):
                    self.driver("act", key="cmd+w", measure=False)
            if way == "close button":
                asked = self.asked(way, "still working")
            else:  # Without a tab, Command-W may also do nothing at all: then the window and the reply must both go on.
                asked = self.question() is not None
                print(f"      Command-W {'asks' if asked else 'asks nothing'}", file=sys.stderr, flush=True)
                answer = answer if asked else "Cancel"
            self.arriving()  # Or the reply ended by itself and the answer would mean nothing.
            if asked:
                self.answer(answer)
            pieces = len(self.model.sent_ns)
            time.sleep(3)
            more = len(self.model.sent_ns) - pieces
            if answer == "Cancel":
                self.note(self.alive() and more > 0, f"{self.case}: the window stays and the reply goes on", f"{more} more pieces")
            else:
                self.note(not self.alive() and not more and not self.model.finished, f"{self.case}: the window closes and the reply ends", f"{more} more pieces")
        finally:
            self.stop_model()

    def outline_follows_edits(self):
        """A function typed into the open file appears in the outline, and goes
        when it is deleted, without another file being selected."""
        def listed(prefix, want, seconds):
            deadline = time.time() + seconds
            while bool(self.driver("labelled", prefix=f"Jump to symbol {prefix}")["found"]) != want:
                if time.time() > deadline:
                    return False
                time.sleep(0.2)
            return True
        self.open_file("small.c")
        if not listed("step", True, 20):
            raise Invalid("the outline lists none of the file's functions, so this would prove nothing")
        self.place_caret(self.line_at(2))  # An empty line.
        self.driver("act", text="void aaqnew", measure=False)
        for key in ("shift+9", "shift+0", ";", "escape"):
            self.driver("act", key=key, measure=False)
        appeared = listed("aaqnew", True, 10)
        self.driver("png", path=str(self.options.out / f"{self.label}-outline-edit.png"))
        for _ in "void aaqnew();":
            self.driver("act", key="delete", measure=False)
        gone = listed("aaqnew", False, 10)
        self.driver("act", key=self.keys["save"], measure=False)
        if not appeared:
            raise Invalid("a function typed into the file did not appear in the outline within 10 seconds")
        if not gone:
            raise Invalid("a deleted function was still in the outline after 10 seconds")
        return {}

    def outline(self):
        """What the symbol outline does for a click, and what it tells
        accessibility. It writes findings and gives no verdict. It does not use
        VoiceOver, so it cannot show whether VoiceOver walks past the last row."""
        prefix, wanted = "Jump to symbol ", nested_source()[1]
        order, line_of, findings = [name for name, _ in wanted], dict(wanted), {}

        def rows():
            found = self.driver("labelled", prefix=prefix)["found"]
            return [{**row, "name": row["label"][len(prefix):].split("(")[0]} for row in found]

        def on_screen(listed):
            return [row for row in listed if row["box"] and row["area"] and row["box"][1] >= row["area"][1] and row["box"][3] <= row["area"][3]]

        def note(step, **facts):
            findings[step] = facts
            print(f"    outline {step}: {facts}", file=sys.stderr)

        def shows(name):
            seen = self.lines("nested.swift")
            return {"symbol_line": line_of[name], "first_line": seen["first"], "last_line": seen["last"],
                    "symbol_on_screen": seen["first"] <= line_of[name] <= seen["last"]}

        def in_order(names):
            places = [order.index(name) for name in names if name in line_of]
            return places == sorted(set(places)) and len(places) == len(names)

        self.open_file("nested.swift")
        deadline = time.time() + 90
        while not on_screen(rows()):
            if time.time() > deadline:
                raise Invalid("no outline rows appeared within 90 s")
            time.sleep(1)
        time.sleep(3)
        listed = rows()
        visible = on_screen(listed)
        names = [row["name"] for row in listed]
        note("at first", symbols=len(order), in_tree=len(listed), on_screen=len(visible), in_document_order=in_order(names),
             first_label=listed[0]["label"], roles=sorted({row["role"] for row in listed}), actions=sorted({one for row in listed for one in row["actions"]}),
             values=sorted({row["value"] for row in listed}), parents_without_a_value=[row["name"] for row in listed if row["name"].startswith("Part") and not row["value"]][:3],
             leaves_with_a_value=[row["name"] for row in listed if row["name"].startswith("step") and row["value"]][:3],
             header=[row["label"] for word in ("Collapse outline", "Expand outline") for row in self.driver("labelled", prefix=word)["found"]])
        self.driver("record", path=str(self.options.out / f"{self.label}-{self.index}-outline.mp4"))
        try:
            # A real click, on a symbol far enough down to be off the editor's screen.
            middle = visible[len(visible) // 2]
            at = [(middle["box"][0] + middle["box"][2]) / 2, (middle["box"][1] + middle["box"][3]) / 2]
            before = self.lines("nested.swift")["first"]
            self.driver("act", click=at, measure=False)
            self.driver("sharp", path=str(self.options.out / f"{self.label}-outline-clicked.png"))
            note("click", name=middle["name"], first_line_before=before, **shows(middle["name"]))

            parent = next((row for row in on_screen(rows()) if row["name"].startswith("Part")), None)
            if parent:
                kids = [name for name in order if name.startswith(f"step{parent['name'][4:]}x")]
                arrow = [parent["box"][0] + 14 / WINDOW[0], (parent["box"][1] + parent["box"][3]) / 2]
                for step in ("arrow closes", "arrow opens"):
                    before = self.lines("nested.swift")["first"]
                    self.driver("act", click=arrow, measure=False)
                    left = [name for name in kids if name in [row["name"] for row in rows()]]
                    note(step, parent=parent["name"], children_listed=len(left), of=len(kids),
                         editor_moved_lines=abs(self.lines("nested.swift")["first"] - before))
                    self.picture(f"outline-{step.replace(' ', '-')}")

                for step in ("Collapse symbol", "Expand symbol"):
                    before = self.lines("nested.swift")["first"]
                    try:
                        self.driver("labelled", prefix=prefix, label=parent["label"], action=step)
                    except Invalid as problem:
                        note(f"accessibility {step}", failed=str(problem))
                        break
                    listed_now = rows()
                    note(f"accessibility {step}", children_listed=sum(row["name"] in kids for row in listed_now), of=len(kids),
                         value=next((row["value"] for row in listed_now if row["name"] == parent["name"]), None),
                         editor_moved_lines=abs(self.lines("nested.swift")["first"] - before))

            # The last row offered: can accessibility bring it into view, and do more follow?
            last = rows()[-1]
            try:
                revealed = self.driver("labelled", prefix=prefix, label=last["label"], action="AXScrollToVisible")["result"]
            except Invalid as problem:
                revealed = str(problem)
            after = rows()
            note("reveal last row", name=last["name"], result=revealed, now_on_screen=last["name"] in [row["name"] for row in on_screen(after)],
                 last_row_now=after[-1]["name"], in_tree=len(after))

            # Then scroll the list as a person would, reading the tree at each stop.
            area, heard, stops = listed[0]["area"], [], 0
            while stops < 80:
                now = [row["name"] for row in rows()]
                fresh = [name for name in now if name not in heard]
                heard += fresh
                stops += 1
                try:
                    self.driver("motion", at=[(area[0] + area[2]) / 2, (area[1] + area[3]) / 2], points_per_s=900, duration_ms=300, moving=True)
                except Invalid:
                    break  # Nothing moved: the end of the list.
                time.sleep(0.4)
            missing = [name for name in order if name not in heard]
            note("scrolling the list", stops=stops, heard=len(heard), never_offered=len(missing), examples=missing[:5],
                 each_reading_in_order=in_order([row["name"] for row in rows()]), reached_last=order[-1] in heard)

            target = on_screen(rows())[0]
            before = self.lines("nested.swift")["first"]
            try:
                pressed = self.driver("labelled", prefix=prefix, label=target["label"], action="AXPress")["result"]
            except Invalid as problem:
                pressed = str(problem)
            note("accessibility press", name=target["name"], result=pressed, first_line_before=before, **shows(target["name"]))
        finally:
            self.driver("record")
            (self.options.out / f"{self.label}-{self.index}-outline.json").write_text(json.dumps(findings, indent=1))
        return {}

    def scrolling(self, name, **options):
        if self.front != name:
            self.open_file(name)
        self.in_front(name)
        self.check_panels()
        return self.driver("motion", at=self.keys["editor_at"], duration_ms=4_000, **options)

    def start_model(self):
        self.model = PacedModel(MODEL_PORT, reply_text(), helper_answer).__enter__()

    def stop_model(self):
        if self.model:
            self.model.__exit__()

    def start_reply(self):
        """Sends a message and returns once the reply has begun to arrive."""
        self.start_model()
        self.driver("act", **({"click": self.keys["chat_box"]} if "chat_box" in self.keys else {"key": self.keys["chat"]}), measure=False)
        self.driver("act", text="summarize the loader", measure=False)
        self.sent = self.driver("usage")["ns"]
        shown = self.driver("act", key="return", min_area=0.002, settle=False)
        deadline = time.time() + 120
        while not self.model.sent_ns:
            if time.time() > deadline:
                raise Invalid(NO_REPLY)
            time.sleep(0.02)
        return {"first_ms": shown["first_ms"], "wait_for_model_ms": (self.model.sent_ns[0] - self.sent) / 1e6}

    def arriving(self):
        if not self.model or not self.model.sent_ns:
            raise Invalid("no reply was arriving")
        if self.model.finished or self.model.failure:
            raise Invalid(self.model.failure or "the reply had already finished arriving")

    def stream_reply(self):
        started = self.start_reply()
        seen = self.driver("watch", duration_ms=7_000)
        self.arriving()  # Or the end of the watch saw a finished reply.
        return {**started, **{key: value for key, value in seen.items() if key != "ok"}}

    def scroll_while_streaming(self):
        self.arriving()
        moved = self.driver("motion", at=self.keys["chat_at"], points_per_s=-1_200, swing=300, duration_ms=3_000, moving=True)
        self.arriving()
        return moved

    LONG_CHAT = 150  # Questions, each with an answer.

    def send_message(self, text):
        self.driver("act", click=self.keys["chat_box"], measure=False)
        self.driver("act", text=text, measure=False)
        self.driver("act", key="return", measure=False)

    def long_chat(self):
        """A project with one chat of 300 short messages. Burin writes it itself,
        once, by asking the stand-in model; each trial then starts from a copy."""
        kept = ROOT / "fixtures.noindex" / "long-chat"
        if (kept / ".complete").exists():
            return kept
        shutil.rmtree(kept, ignore_errors=True)
        answer = "<user_response>Answer {0}. The loader reads the file, then `open()` checks step {0}.\n</user_response><done>##DONE##</done>"
        self.model = PacedModel(MODEL_PORT, answer.format, helper_answer, chunks_per_s=1_000, chunk_length=200).__enter__()
        try:
            self.relaunch()
            for number in range(1, self.LONG_CHAT + 1):
                self.send_message(f"question {number} about the loader")
                deadline = time.time() + 30
                while self.model.requests.count("stream") < number or not self.model.finished:
                    if time.time() > deadline:
                        raise Invalid(f"question {number} of the long chat got no reply")
                    time.sleep(0.05)
                self.model.finished = False
                time.sleep(1.2)
                if number % 25 == 0:
                    self.driver("png", path=str(self.options.out / f"long-chat-{number}.png"))
                    print(f"      {number} questions answered", file=sys.stderr, flush=True)
            time.sleep(3)
        finally:
            self.stop_model()
            self.driver("quit")
        clone(self.project, kept)
        (kept / ".complete").touch()
        return kept

    def reply_to_reader(self, away):
        """Frames and main-thread answers while a long reply arrives in a long
        chat, with the reader `away` points above the end."""
        kept = self.long_chat()
        self.driver("quit")
        self.project = clone(kept, self.work / "project")
        self.relaunch()
        time.sleep(3)
        self.model = PacedModel(MODEL_PORT, reply_text(), helper_answer).__enter__()
        self.model.go.clear()
        try:
            self.send_message("summarize the loader")
            deadline = time.time() + 60
            while "stream" not in self.model.requests:
                if time.time() > deadline:
                    raise Invalid(NO_REPLY)
                time.sleep(0.02)
            time.sleep(1)
            if away:
                self.driver("motion", at=self.keys["chat_at"], points_per_s=-3_000, duration_ms=1_000 * away / 3_000, moving=True)
            time.sleep(2)
            picture = f"{self.label}-{self.index}-reply-{away}"
            self.driver("png", path=str(self.options.out / f"{picture}-before.png"))
            self.model.go.set()
            before = self.driver("usage")
            seen = self.driver("watch", duration_ms=14_000, may_be_still=bool(away))
            after = self.driver("usage")
            self.arriving()
            self.check_reply(timeout=120)
            time.sleep(2)
            self.driver("png", path=str(self.options.out / f"{picture}-after.png"))
            return {**{key: value for key, value in seen.items() if key != "ok"}, "cpu_s": after["cpu_s"] - before["cpu_s"]}
        finally:
            self.stop_model()

    def finish_reply(self):
        """From the last piece sent to a finished, still conversation."""
        if not self.model:
            raise Invalid("no reply was arriving")
        self.check_reply(timeout=120)
        done = self.driver("usage")["ns"]
        if self.model.failure or not self.model.finished:
            raise Invalid(self.model.failure or "the app logged a finished reply before the model had sent it all")
        self.driver("still", quiet_ms=1_500, timeout_ms=60_000)
        pieces = self.model.sent_ns
        late = max(second - first for first, second in zip(pieces, pieces[1:])) / 1e6
        if late > 250:
            raise Invalid(f"the stand-in model itself paused for {late:.0f} ms, so the pace was not steady")
        print(f"    {len(pieces)} pieces in {(pieces[-1] - pieces[0]) / 1e9:.1f} s, longest pause {late:.0f} ms; "
              f"requests {self.model.requests}", file=sys.stderr)
        return {"reply_ms": (done - self.sent) / 1e6, "catch_up_ms": (done - pieces[-1]) / 1e6}

    def scroll_conversation(self):
        if self.scenarios.get("finish_reply", {}).get("status") != "valid":
            raise Invalid("there is no conversation to scroll, because the reply did not finish")
        return self.driver("motion", at=self.keys["chat_at"], points_per_s=-1_800, swing=600, duration_ms=3_000)

    def check_reply(self, timeout=5):
        deadline = time.time() + timeout
        while not any(REPLY_MARKER in log.read_text(errors="replace") for log in (self.project / ".burin/logs").glob("*.md")):
            if time.time() > deadline:
                raise Invalid(NO_REPLY)
            time.sleep(0.05)

    def idle(self):
        seconds = self.options.idle_seconds
        time.sleep(3)
        before = self.driver("usage")
        time.sleep(seconds)
        after = self.driver("usage")
        elapsed = (after["ns"] - before["ns"]) / 1e9
        return {"idle_cpu_percent": 100 * (after["cpu_s"] - before["cpu_s"]) / elapsed,
                "idle_wakeups_per_s": (after["wakeups"] - before["wakeups"]) / elapsed}

    def run(self):
        try:
            if self.options.no_input:
                self.run_without_input()
            else:
                self.run_with_input()
        finally:
            self.stop_model()
            try:
                self.driver("quit")
            except Invalid:
                pass
        return {"trial": self.index, "scenarios": self.scenarios, "hues": self.hues, "title": self.title, "language_servers": self.servers}

    def run_without_input(self):
        self.measure("launch_cold", lambda: self.launch(capture=False))
        if "launch_cold" not in self.scenarios and not self.skips("launch_warm"):
            self.launch(capture=False)  # As in run_with_input.
        self.driver("quit")
        self.measure("launch_warm", lambda: self.launch(capture=False))
        self.measure("idle_empty", self.idle)
        if not self.is_burin:
            return
        self.driver("quit")
        automation = {
            "BURIN_UI_AUTOMATION": "1", "BURIN_UI_TEST_PROJECT_PATH": str(self.project),
            "BURIN_UI_TEST_FILE_PATH": str(self.project / "large.c"),
            "BURIN_UI_TEST_PROMPT": "summarize the loader",
        }

        def turn():
            self.start_model()
            launched = self.launch(capture=False, env=automation)
            self.check_reply(timeout=120)
            return {"start_ns": launched["start_ns"], "reply_ms": self.driver("usage")["ns"] / 1e6 - launched["start_ns"] / 1e6}
        self.measure("launch_and_turn", turn)

    def run_with_input(self):
        self.measure("launch_cold", self.launch)
        if "launch_cold" not in self.scenarios and not self.skips("launch_warm"):
            self.launch()  # A new copy of an app starts cold, whatever the next launch is called.
        self.driver("quit")
        self.measure("launch_warm", self.launch)
        if "launch_warm" not in self.scenarios:
            self.launch()
        if not self.keys.get("welcome"):
            self.driver("frame", size=WINDOW)
        self.measure("idle_empty", self.idle)
        if self.keys.get("no_project"):
            self.options.scenarios = [name for name in self.options.scenarios or TEXT_SCENARIOS if name in TEXT_SCENARIOS]
        elif self.skips("open_project"):
            self.open_project()
        self.measure("open_project", self.open_project)
        self.driver("frame", size=WINDOW)
        if self.options.scenarios and "background_typing" in self.options.scenarios:
            # Only by name: with --files 5000 it can take minutes.
            self.measure("background_typing", self.background_typing)
        self.measure("project_background", self.background)
        # Small file first, then everything the large files could slow down,
        # so a large-file problem shows in the scenarios named for it.
        self.measure("open_small", lambda: self.open_file("small.c", quiet_ms=OPEN_QUIET_MS))
        if self.front:
            self.hues, self.title = self.driver("hues")["hues"], self.driver("title")
        if self.keys.get("pin_tab"):
            self.driver("act", key=self.keys["pin_tab"], measure=False)
        self.measure("type_small", lambda: self.typing("small.c"))
        self.measure("command_palette", lambda: self.repeat(5, "palette"))
        self.measure("quick_open", lambda: self.repeat(5, "quick_open"))
        self.measure("project_search", lambda: self.repeat(3, "search"))
        self.measure("toggle_sidebar", lambda: self.repeat(6, "sidebar", close=None, min_area=0.05))
        if self.is_burin:
            self.measure("toggle_assistant", lambda: self.repeat(6, "assistant", close=None, min_area=0.05))
        self.measure("toggle_terminal", lambda: self.repeat(6, "terminal", close=None, min_area=0.05))
        self.measure("resize_window", lambda: self.driver("motion", resize=True, points_per_s=600, duration_ms=3_000))
        self.measure("settings", lambda: self.repeat(3, "settings", min_area=0.05))
        if self.is_burin:
            # One reply, watched in three parts while it arrives.
            self.measure("stream_reply", self.stream_reply)
            self.measure("scroll_while_streaming", self.scroll_while_streaming)
            self.measure("finish_reply", self.finish_reply)
            self.stop_model()
            self.measure("scroll_conversation", self.scroll_conversation)
        self.measure("open_large", lambda: self.open_file("large.c", quiet_ms=OPEN_QUIET_MS))
        self.measure("type_large", lambda: self.typing("large.c", 12))
        self.measure("scroll_editor", lambda: self.scrolling("large.c"))
        self.measure("switch_tabs", self.switch_tabs)
        self.measure("switch_tabs_no_sidebar", self.switch_tabs_no_sidebar)
        self.front = None
        self.measure("toggle_sidebar_large", lambda: self.repeat(6, "sidebar", close=None, min_area=0.05))
        if self.is_burin:
            self.measure("toggle_assistant_large", lambda: self.repeat(6, "assistant", close=None, min_area=0.05))
        self.measure("idle_loaded", self.idle)
        if self.is_burin and not self.skips("idle_loaded"):
            self.evidence("idle-sample", "sample", str(self.pid), "10")
        self.measure("open_longlines", lambda: self.open_file("longlines.json", quiet_ms=OPEN_QUIET_MS))
        self.measure("scroll_longlines", lambda: self.scrolling("longlines.json", swing=1_500))
        if self.is_burin and not self.skips("close_all_tabs"):
            self.measure("close_all_tabs", self.close_tabs)
            self.evidence("footprint", "footprint", "-p", str(self.pid))
            self.evidence("heap", "heap", "-s", str(self.pid))
        if self.options.scenarios and "large_tracked_edit" in self.options.scenarios:
            # Only by name: it can leave the app broken, and it wants a fresh launch.
            self.measure("large_tracked_edit", self.large_edit)
        if self.options.scenarios and "first_click" in self.options.scenarios:
            self.measure("first_click", self.first_click)
        # Closer looks, by name only, each in an app of its own.
        (self.project / "nested.swift").write_text(nested_source()[0])
        (self.project / "second.c").write_text(c_source(200, 900_777))
        looks = {"switch_small": ([], self.switch_small), "outline": ([], self.outline), "outline_follows_edits": ([], self.outline_follows_edits), "after_switch_keyboard": ([], self.after_switch_keyboard), "after_switch_list": ([], self.after_switch_list), "undo_word": ([], self.undo_word), "crash_recovery": ([], self.crash_recovery), "unsaved_work": ([], self.unsaved_work), "second_window": ([], self.second_window), "open_folder_after_close": ([], self.open_folder_after_close),
                 "open_folder_two_windows": ([], self.open_folder_two_windows), "open_ready": ([], self.open_ready), "large_scroll": ([], self.large_scroll), "resize_anchor": ([], self.resize_anchor),
                 **{f"gutter_{scheme}": (["-burin_colorScheme", scheme], lambda scheme=scheme: self.gutter_looks(scheme)) for scheme in ("light", "dark")},
                 **{f"title_{scheme}": (["-burin_colorScheme", scheme], lambda scheme=scheme: self.title_bar(scheme)) for scheme in ("light", "dark")}}
        for name, (args, body) in looks.items():
            # Every new Burin bundle gets these checks, asked for or not.
            standing = name.startswith(STANDING) and self.is_burin and self.label == "head" and self.index == 1
            if name in (self.options.scenarios or ["switch_small"]) or standing:
                # A timing starts the app as any other launch does, and other editors read unknown arguments as files.
                self.relaunch(*args, **({"scroll_bars": ()} if name == "switch_small" else {}))
                self.measure(name, body)

    def skips(self, name):
        if name == "launch_cold" and self.options.in_place:
            return True  # Its pages may still be cached, so the name would be false.
        return bool(self.options.scenarios) and not name.startswith(STANDING) and name not in self.options.scenarios


# ----------------------------------------------------------------- commands

def app_identity(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    binary = app / "Contents/MacOS" / info["CFBundleExecutable"]
    return {"path": str(app), "version": info.get("CFBundleShortVersionString"),
            "executable_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(), **build_record(app)}


def build_record(app):
    """The commit and library versions `build` wrote beside the bundle."""
    path = app.parent / "build.json"
    return json.loads(path.read_text()) if path.exists() else {"commit": None, "libraries": None}


def library_warnings(base, head):
    base, head = base["app"].get("libraries"), head["app"].get("libraries")
    if base == head and base:
        return []
    if not base or not head:
        return ["library versions are not recorded for both builds, so a library may explain a difference"]
    return [f"{name} differs: {base.get(name, 'absent')[:12]} and {head.get(name, 'absent')[:12]}"
            for name in sorted(set(base) | set(head)) if base.get(name) != head.get(name)]


def summarize(trials):
    summary = {}
    for name in dict.fromkeys(name for trial in trials for name in trial["scenarios"]):
        entries = [trial["scenarios"].get(name, {"status": "invalid", "reasons": ["not reached"]}) for trial in trials]
        valid = [entry for entry in entries if entry["status"] == "valid"]
        metrics = {}
        for key in sorted({key for entry in valid for key in entry["metrics"]}):
            values = [entry["metrics"][key] for entry in valid if key in entry["metrics"]]
            metrics[key] = {"median": statistics.median(values), "min": min(values), "max": max(values), "n": len(values),
                            "trial_sd": statistics.stdev(values) if len(values) > 1 else None}
        summary[name] = {"valid": len(valid), "invalid": len(entries) - len(valid), "metrics": metrics,
                         "reasons": sorted({reason for entry in entries for reason in entry["reasons"]})}
    return summary


def command_run(options):
    options.out = Path(options.out).expanduser().resolve()
    options.out.mkdir(parents=True, exist_ok=True)
    options.project = Path(options.project).expanduser() if options.project else make_fixture(
        ROOT / "fixtures.noindex" / f"project-4-{options.files}", options.files)
    options.env = dict(pair.split("=", 1) for pair in options.env)
    options.keys = {**KEYMAPS[options.keymap], **dict(pair.split("=", 1) for pair in options.key)}
    driver = Driver()
    state = driver("host")
    problems = host_problems(state, needs_input=not options.no_input)
    if not problems and not options.no_input:
        problems = [problem for problem in [claim_screen(driver)] if problem]
    if problems and not options.no_input:
        driver.close()
        print("REFUSED: " + "; ".join(problems), file=sys.stderr)
        return 3
    apps = {"head": options.app}
    if options.baseline:
        apps["base"] = options.baseline
    trials = {label: [] for label in apps}
    for index in range(1, options.trials + 1):
        # Alternate which build goes first, so drift does not favor either.
        for label in sorted(apps, reverse=index % 2 == 0):
            print(f"trial {index}/{options.trials} {label}", file=sys.stderr, flush=True)
            trial = Trial(driver, options, apps[label], index, label)
            try:
                trials[label].append(trial.run())
            except Invalid as problem:
                trial.scenarios["session"] = {"status": "invalid", "reasons": [str(problem)], "samples": {}, "metrics": {}}
                trials[label].append({"trial": index, "scenarios": trial.scenarios})
                print(f"  trial {index} stopped: {problem}", file=sys.stderr)
    driver.close()
    paths = {}
    for label, app in apps.items():
        paths[label] = options.out / f"{label}.json"
        paths[label].write_text(json.dumps({
            "schema": 1, "app": app_identity(Path(app).expanduser()), "host": {"name": platform.node(), **state},
            "keymap": options.keymap, "in_place": options.in_place, "project": str(options.project), "stall_ms": options.stall_ms, "input": not options.no_input,
            "highlighted": highlighted(trials[label]),
            "summary": summarize(trials[label]), "trials": trials[label]}, indent=1))
        print_summary(label, json.loads(paths[label].read_text()))
        print(f"wrote {paths[label]}")
    if options.baseline:
        compare(paths["base"], paths["head"])
    bad = sum(entry["invalid"] for label in apps for entry in summarize(trials[label]).values())
    return 1 if bad else 0


HEADLINES = ("first_p50", "first_p95", "settle_p50", "key_to_screen_p50", "key_to_screen_p95", "key_to_screen_worst",
             "window_p50", "interactive", "until_calm_p50", "reply_p50", "hitch_ms_per_s", "dropped_frames", "main_stalls_16ms",
             "main_stalls_100ms", "main_busy_worst", "cpu_s", "footprint_mb", "idle_cpu_percent", "idle_wakeups_per_s",
             "stuck_git_calls", "agent_replied", "frame_gap_worst", "wait_for_model_p50", "answer_p95", "answer_worst", "catch_up_p50",
             *(f"to_{size}_{what}_p50" for size in ("small", "large") for what in ("first", "text", "settle")),
             "background_cpu_s", "busy_key_to_screen_p50", "busy_key_to_screen_p95", "calm_key_to_screen_p50", "calm_key_to_screen_p95")


def print_summary(label, result):
    print(f"\n{label}: {result['app']['path']}" + (" (run in place, so never launched cold)" if result.get("in_place") else ""))
    for name, entry in result["summary"].items():
        print(f"  {name}: {entry['valid']} valid, {entry['invalid']} invalid" +
              (f" ({'; '.join(entry['reasons'])})" if entry["reasons"] else ""))
        for key in HEADLINES:
            if key in entry["metrics"]:
                value = entry["metrics"][key]
                noise = f"  sd {value['trial_sd']:.2f}" if value["trial_sd"] is not None else ""
                print(f"    {key:<20} {value['median']:>10.2f}  [{value['min']:.2f}, {value['max']:.2f}]{noise}")


def highlighted(trials):
    """Whether the C file was shown in color. None means it was not looked at."""
    hues = [trial["hues"] for trial in trials if trial.get("hues") is not None]
    return min(hues) >= 2 if hues else None


CONDITIONS = ("name", "display_points", "display_pixels", "refresh_hz")


# Named before looking at results: the figures a verdict is given on. The rest
# are printed only with --all, to explain a primary metric that moved.
PRIMARY = {
    **dict.fromkeys(("launch_cold", "launch_warm", "command_palette", "quick_open", "project_search", "settings"), ("first_p50",)),
    **dict.fromkeys(("toggle_sidebar", "toggle_terminal", "toggle_sidebar_large", "toggle_assistant", "toggle_assistant_large"), ("first_p50",)),
    "switch_small": ("text_p50",),
    **dict.fromkeys(("switch_tabs", "switch_tabs_no_sidebar"), ("to_small_text_p50", "to_large_text_p50")),
    **dict.fromkeys(("open_project", "open_small", "open_large", "open_longlines"), ("settle_p50",)),
    **dict.fromkeys(("type_small", "type_large"), ("key_to_screen_p50", "key_to_screen_p95")),
    **dict.fromkeys(("scroll_editor", "scroll_longlines", "scroll_conversation", "scroll_while_streaming", "resize_window"), ("hitch_ms_per_s",)),
    "project_background": ("until_calm_p50",), "background_typing": ("until_calm_p50", "busy_key_to_screen_p95"),
    # The main thread's slowest answers say whether arriving text blocks the
    # app. Paint gaps alone cannot: an app may choose to draw text less often.
    "stream_reply": ("answer_p95", "hitch_ms_per_s"), "finish_reply": ("catch_up_p50",),
    "idle_empty": ("idle_cpu_percent", "footprint_mb"), "idle_loaded": ("idle_cpu_percent", "footprint_mb"),
    "close_all_tabs": ("footprint_after_60s_mb",),
}


def paired_rows(base, head):
    by_trial = [{trial["trial"]: trial["scenarios"] for trial in result["trials"]} for result in (base, head)]
    rows, unmeasured = [], []
    for name in dict.fromkeys([*base["summary"], *head["summary"]]):
        pairs = [(by_trial[0][n][name]["metrics"], by_trial[1][n][name]["metrics"])
                 for n in sorted(set(by_trial[0]) & set(by_trial[1]))
                 if all(name in side[n] and side[n][name]["status"] == "valid" for side in by_trial)]
        if len(pairs) < 5:
            unmeasured.append(f"{name}: {len(pairs)} valid pairs, 5 needed")
            continue
        for key in sorted(set().union(*(set(b) | set(h) for b, h in pairs))):
            both = [(b[key], h[key]) for b, h in pairs if key in b and key in h]
            if len(both) < 5:
                unmeasured.append(f"{name} {key}: {len(both)} valid pairs, 5 needed")
                continue
            low, high = bootstrap([h - b for b, h in both])
            rows.append({"scenario": name, "metric": key, "pairs": len(both), "primary": key in PRIMARY.get(name, ()),
                         "base": statistics.fmean(b for b, _ in both), "delta": statistics.fmean(h - b for b, h in both),
                         "ci95": [low, high], "verdict": "worse" if low > 0 else "better" if high < 0 else "no clear change"})
    return rows, unmeasured


def compare(base_path, head_path, noise=None, show_all=False):
    """`noise` is the output folder of a run with the same bundle on both sides."""
    base, head = (json.loads(Path(path).read_text()) for path in (base_path, head_path))
    conditions = [{**{key: result["host"][key] for key in CONDITIONS},
                   **{key: result[key] for key in ("project", "input", "highlighted")}} for result in (base, head)]
    differing = [f"{key}: {conditions[0][key]} and {conditions[1][key]}" for key in conditions[0]
                 if conditions[0][key] != conditions[1][key]]
    if differing:
        print("REFUSED: the runs were taken under different conditions.\n  " + "\n  ".join(differing))
        return {"rows": [], "unmeasured": differing}
    warnings = library_warnings(base, head)
    rows, unmeasured = paired_rows(base, head)
    same_app = base["app"].get("executable_sha256") == head["app"].get("executable_sha256")
    if noise:
        same = [json.loads((Path(noise) / f"{side}.json").read_text()) for side in ("base", "head")]
        if same[0]["app"].get("executable_sha256") != same[1]["app"].get("executable_sha256"):
            raise SystemExit("REFUSED: --noise needs a run with the same bundle on both sides")
        quiet = paired_rows(*same)[0]
        flagged = sum(row["verdict"] != "no clear change" for row in quiet)
        warnings.append(f"the same bundle against itself flagged {flagged} of {len(quiet)} metrics; about {len(quiet) // 20} is chance")
        # The most two identical builds plausibly differ by on this metric.
        floor = {(row["scenario"], row["metric"]): max(map(abs, row["ci95"])) for row in quiet}
        for row in rows:
            row["noise"] = floor.get((row["scenario"], row["metric"]))
            if row["verdict"] != "no clear change" and (row["noise"] is None or abs(row["delta"]) <= row["noise"]):
                row["verdict"] = "within noise" if row["noise"] is not None else "noise not measured"
    elif not same_app:
        warnings.append("no --noise run given, so a small shift between builds may be ordinary variation")
    for warning in warnings:
        print(f"WARNING: {warning}")
    print("\nhead minus base, paired by trial; every metric is lower-is-better")
    print(f"{'scenario':<22}{'metric':<24}{'base':>10}{'delta':>10}   95% interval")
    for row in rows:
        if show_all or row["primary"]:
            beyond = f"  noise {row['noise']:.2f}" if row.get("noise") is not None else ""
            print(f"{row['scenario']:<22}{row['metric']:<24}{row['base']:>10.2f}{row['delta']:>+10.2f}   "
                  f"[{row['ci95'][0]:+.2f}, {row['ci95'][1]:+.2f}]{beyond}  {row['verdict']}  n={row['pairs']}")
    # About 1 metric in 20 is flagged by chance alone, so say how many were read.
    for label, group in (("primary", [row for row in rows if row["primary"]]), ("in all", rows)):
        print(f"{len(group)} metrics {label}, {sum(row['verdict'] in ('worse', 'better') for row in group)} flagged")
    if unmeasured:
        print("NOT MEASURED:\n  " + "\n  ".join(unmeasured))
    return {"rows": rows, "unmeasured": unmeasured, "warnings": warnings}


def command_compare(options):
    result = compare(options.base, options.head, options.noise, options.all)
    if options.json:
        Path(options.json).write_text(json.dumps(result, indent=1))
    return 1 if result["unmeasured"] or not result["rows"] else 0


def command_doctor(_options):
    driver = Driver()
    state = driver("host")
    driver.close()
    problems = host_problems(state)
    print(json.dumps({**state, "ready": not problems, "problems": problems}, indent=1))
    return 1 if problems else 0


def command_selftest(options):
    """The rig must report a delay it was not told about, and refuse a no-op."""
    driver = Driver()
    problems = host_problems(driver("host")) or [problem for problem in [claim_screen(driver)] if problem]
    if problems:
        driver.close()
        print("REFUSED: " + "; ".join(problems))
        return 3
    app = ROOT / "work.noindex" / "PerfTarget.app"
    shutil.rmtree(app, ignore_errors=True)
    (app / "Contents/MacOS").mkdir(parents=True)
    shutil.copy(driver.binary, app / "Contents/MacOS/target")
    (app / "Contents/Info.plist").write_text(
        '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>target</string>'
        '<key>CFBundleIdentifier</key><string>com.burin.perf-target</string><key>CFBundlePackageType</key><string>APPL</string>'
        '<key>NSHighResolutionCapable</key><true/></dict></plist>')
    results = {}
    try:
        for stall in (0, options.stall_ms):
            driver("launch", app=str(app), env={"PERF_TARGET": "1", "PERF_TARGET_STALL_MS": str(stall)})
            typed = driver("type", keys=["x", "delete"] * 30, at=[0.6, 0.5])["samples_ms"]
            moved = driver("motion", at=[0.2, 0.5], duration_ms=4_000)
            results[stall] = {**spread("key_to_screen", typed), **frame_metrics(moved["gaps_ms"], moved["duration_ms"])}
            if stall == 0:
                try:
                    driver("act", key="cmd+j", timeout_ms=1_500)
                    refused = False
                except Invalid:
                    refused = True
            driver("quit")
            driver("launch", app=str(app), env={"PERF_TARGET": "1", "PERF_TARGET_STALL_MS": str(stall), "PERF_TARGET_STREAM": "1"})
            time.sleep(6)
            seen = driver("watch", duration_ms=4_000)
            results[stall].update({f"stream_{key}": value for key, value in {
                **frame_metrics(seen["gaps_ms"], seen["duration_ms"]), "answer_worst": max(seen["answer_ms"])}.items()})
            driver("quit")
        driver("launch", app=str(app), env={"PERF_TARGET": "1", "PERF_TARGET_STALL_MS": str(options.stall_ms), "PERF_TARGET_LATE_MS": "85"})
        late = driver("type", keys=["x"] * 15 + ["delete"] * 15, at=[0.6, 0.5])
        driver("quit")
    finally:
        driver.close()
    quiet, slow = results[0], results[options.stall_ms]
    typing = slow["key_to_screen_p50"] - quiet["key_to_screen_p50"]
    hitch = slow["hitch_ms_per_s"] - quiet["hitch_ms_per_s"]
    playing = slow["stream_hitch_ms_per_s"] - quiet["stream_hitch_ms_per_s"]
    answer = slow["stream_answer_worst"]
    # The calibration app stalls twice a second while it scrolls. A stall shows
    # as whole late frames, so up to one frame of each is lost to rounding.
    checks = {
        f"typing delay of {options.stall_ms} ms is reported as {typing:.1f} ms": abs(typing - options.stall_ms) <= REFRESH_MS,
        f"scroll stalls of {2 * options.stall_ms} ms/s are reported as {hitch:.1f} ms/s": abs(hitch - 2 * options.stall_ms) <= 0.25 * 2 * options.stall_ms,
        f"an undelayed window scrolls with {quiet['hitch_ms_per_s']:.1f} ms/s of hitches": quiet["hitch_ms_per_s"] < 10,
        f"stalls while it moves by itself are reported as {playing:.1f} ms/s": abs(playing - 2 * options.stall_ms) <= 0.25 * 2 * options.stall_ms,
        f"its slowest answer meanwhile is {answer:.1f} ms": 0.5 * options.stall_ms <= answer <= options.stall_ms + 2 * REFRESH_MS,
        f"by itself and undelayed it shows {quiet['stream_hitch_ms_per_s']:.1f} ms/s of hitches": quiet["stream_hitch_ms_per_s"] < 10,
        f"{late['other_repaints']} late repaints were seen, and the quickest key still took {min(late['samples_ms']):.1f} ms":
            late["other_repaints"] >= 10 and min(late["samples_ms"]) >= options.stall_ms,
        "a key that does nothing is refused": refused,
    }
    for text, passed in checks.items():
        print(("PASS " if passed else "FAIL ") + text)
    print(json.dumps(results, indent=1))
    return 0 if all(checks.values()) else 1


BUILD_TOOLING = ("build-app-bundle.sh", "scripts/burin-cli-helper-layout.sh", "Makefile")


def command_build(options):
    """Runs on the build host. `--host` has already delivered the commit."""
    source, app = ROOT / "src", ROOT / "builds" / options.ref[:12] / "Burin Code.app"
    if not app.exists():
        subprocess.run(["git", "checkout", "-q", "-f", "--detach", options.ref], cwd=source, check=True)
        if "BURIN_BUNDLE_CONFIGURATION" not in (source / "build-app-bundle.sh").read_text():
            # An older commit cannot build a release bundle. Borrow only the
            # build tooling, so the product source is exactly that commit's.
            subprocess.run(["git", "checkout", options.tooling, "--", *BUILD_TOOLING], cwd=source, check=True)
        env = {**os.environ, "BURIN_BUNDLE_CONFIGURATION": "release", "BURIN_DEV_SIGN_IDENTITY": "-",
               "PATH": f"/opt/homebrew/bin:{Path.home()}/.cargo/bin:{os.environ['PATH']}"}
        with open(ROOT / "build.log", "w") as log:
            if subprocess.run(["nice", "./build-app-bundle.sh"], cwd=source, env=env, stdout=log, stderr=log).returncode:
                print(f"build failed; see {ROOT / 'build.log'}", file=sys.stderr)
                return 1
        clone(source / "Burin Code.app", app)
        resolved = json.loads((source / ".build/workspace-state.json").read_text())["object"]["dependencies"]
        (app.parent / "build.json").write_text(json.dumps({"commit": options.ref, "libraries": {
            one["packageRef"]["identity"]: one["state"].get("checkoutState", {}).get("revision", "local") for one in resolved}}, indent=1))
    print(app)
    return 0


def forward(host, argv, options):
    """Copy the rig to `host` and run the same command there."""
    if options.command == "build":
        repo = HERE.parent.parent
        sha, tooling = (subprocess.run(["git", "rev-parse", f"{ref}^{{commit}}"], cwd=repo, capture_output=True, text=True,
                                       check=True).stdout.strip() for ref in (options.ref, "HEAD"))
        subprocess.run(["ssh", host, "git init -q burin-perf/src"], check=True)
        subprocess.run(["git", "push", "-q", "-f", f"ssh://{host}/~/burin-perf/src", *{f"{one}:refs/perf/{one[:12]}" for one in (sha, tooling)}], cwd=repo, check=True)
        argv = ["build", sha, "--tooling", tooling]
    subprocess.run(["ssh", host, "mkdir -p burin-perf/rig"], check=True)
    files = [str(HERE / name) for name in ("ide-perf.py", "driver.swift", "paced_model.py")] + [str(path) for path in HERE.glob("title-bar-*.png")]
    subprocess.run(["scp", "-q", *files, f"{host}:burin-perf/rig/"], check=True)
    status = subprocess.run(["ssh", host, "python3 -u burin-perf/rig/ide-perf.py " + shlex.join(argv)]).returncode
    if options.command == "run":
        local = Path(options.out)
        local.mkdir(parents=True, exist_ok=True)
        subprocess.run(["scp", "-q", "-r", f"{host}:{options.out}/.", str(local)])
    return status


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", help="run on this Mac over ssh; results are copied back")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("doctor")
    selftest = commands.add_parser("selftest")
    selftest.add_argument("--stall-ms", type=int, default=80)
    build = commands.add_parser("build")
    build.add_argument("ref", nargs="?", default="HEAD")
    build.add_argument("--tooling", default="HEAD", help=argparse.SUPPRESS)
    run = commands.add_parser("run")
    run.add_argument("--app", required=True)
    run.add_argument("--baseline", help="second build, measured in alternation with --app")
    run.add_argument("--trials", type=int, default=10)
    run.add_argument("--out", required=True, help="absolute path, used on both machines")
    run.add_argument("--keymap", choices=sorted(KEYMAPS), default="burin")
    run.add_argument("--key", action="append", default=[], metavar="NAME=CHORD")
    run.add_argument("--project", help="folder holding small.c, large.c and longlines.json")
    run.add_argument("--files", type=int, default=5_000, help="size of the generated project")
    run.add_argument("--scenarios", type=lambda text: text.split(","))
    run.add_argument("--arg", action="append", default=[], help="extra argument for the app; write --arg=-flag for a dash")
    run.add_argument("--in-place", action="store_true",
                     help="run the app where it is, for one that keeps data beside its bundle; drops launch_cold")
    run.add_argument("--env", action="append", default=[], metavar="K=V")
    run.add_argument("--any-panels", action="store_true", help="Burin only: do not insist that every panel is showing")
    run.add_argument("--stall-ms", type=int, default=0, help="Burin only: known delay injected on each key press")
    run.add_argument("--idle-seconds", type=float, default=15)
    run.add_argument("--max-other-cpu", type=float, default=2.5, help="CPU cores other processes may use")
    run.add_argument("--no-input", action="store_true")
    compare_parser = commands.add_parser("compare")
    compare_parser.add_argument("base")
    compare_parser.add_argument("head")
    compare_parser.add_argument("--json")
    compare_parser.add_argument("--noise", help="output folder of a run with the same bundle as --app and --baseline")
    compare_parser.add_argument("--all", action="store_true", help="also print the metrics that are not primary")
    options = parser.parse_args()
    if options.host and options.command != "compare":
        argv = sys.argv[1:]
        at = next(i for i, word in enumerate(argv) if word == "--host" or word.startswith("--host="))
        del argv[at:at + (1 if "=" in argv[at] else 2)]
        return forward(options.host, argv, options)
    return {"doctor": command_doctor, "selftest": command_selftest, "build": command_build,
            "run": command_run, "compare": command_compare}[options.command](options)


if __name__ == "__main__":
    sys.exit(main())
