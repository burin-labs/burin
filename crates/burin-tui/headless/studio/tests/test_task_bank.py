import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

STUDIO = Path(__file__).resolve().parents[1]
ROOT = STUDIO.parents[3]
sys.path.insert(0, str(STUDIO))
from task_bank import load_task, load_tasks
from prepare import prepare


class BankContract(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="studio-contract-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bank = self.root / "bank with ' quote"
        self.bank.mkdir()
        task = self.bank / "tasks" / "repair"
        (task / "project").mkdir(parents=True)
        (task / "hidden").mkdir()
        (task / "task.txt").write_text("Set the exported value to seven.\n")
        (task / "project" / "solution.py").write_text("value = 0\n")
        (task / "hidden" / "check.py").write_text("from solution import value\nassert value == 7\n")
        self.manifest = {
            "schema": "burin.studio_task_bank.v1",
            "tasks": [{"id": "repair", "language": "Python", "license": "MIT",
                       "source": {"kind": "fixture", "origin": "Contract test"},
                       "verify": "python3 -c 'import solution; assert solution.value == 7'",
                       "grade": {"program": sys.executable, "args": ["installed_check.py"],
                                 "files": {"check.py": "installed_check.py"}}, "baseline": None}],
        }
        self.save_manifest()

    def test_public_catalog_contains_only_registered_measured_tasks(self):
        manifest = json.loads((STUDIO / "tasks.json").read_text())
        self.assertIs(manifest.get("published"), True)
        tasks = load_tasks(STUDIO)
        self.assertEqual({task.language for task in tasks.values()}, {"Python", "TypeScript", "Rust", "Go"})
        directories = {path.name for path in (STUDIO / "tasks").iterdir()
                       if path.is_dir() and path.name != "__pycache__"}
        self.assertEqual(directories, set(tasks))
        self.assertTrue(all(task.baseline is not None for task in tasks.values()))
        for task in tasks.values():
            recording = task.baseline["recording"]
            self.assertGreaterEqual(recording["tapes_screened"], len(task.baseline["runs"]))
            self.assertGreaterEqual(recording["redacted_tapes"], 0)
            self.assertLessEqual(recording["redacted_tapes"], recording["tapes_screened"])
            self.assertGreaterEqual(recording["redaction_events"], recording["redacted_tapes"])
            self.assertEqual(recording["branch_blocked"], recording["redaction_events"] > 0)
            for run in task.baseline["runs"]:
                self.assertGreaterEqual(run["payload_redactions"], 0)

    def save_manifest(self):
        (self.bank / "tasks.json").write_text(json.dumps(self.manifest))

    def measured(self):
        published = self.manifest.pop("published", None)
        self.manifest["tasks"][0]["baseline"] = None
        self.save_manifest()
        fingerprint = load_task("repair", self.bank).fingerprint()
        if published is not None: self.manifest["published"] = published
        return {"rough": True, "model": "fixture", "trials": 4, "passed": 1, "pass_rate": 0.25,
                "validated_task_fingerprint": fingerprint,
                "runs": [{"trial": i, "passed": i == 1, "provider_calls": 1,
                          "cost_usd": 0.0, "known_cost_usd": 0.0} for i in range(1, 5)]}

    def test_grade_rejects_seed_accepts_fix_and_keeps_checks_outside_workspace(self):
        task = load_task("repair", self.bank)
        workspace = self.root / "project"
        prepare(task, workspace)
        self.assertFalse((workspace / "hidden").exists())
        command = [sys.executable, str(STUDIO / "grade.py"), "repair", "--bank", str(self.bank), "--workspace", str(workspace)]
        red = subprocess.run(command, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(red.returncode, 0, red.stdout + red.stderr)
        self.assertFalse((workspace / "installed_check.py").exists())
        (workspace / "solution.py").write_text("value = 7\n")
        green = subprocess.run(command, capture_output=True, text=True, timeout=30)
        self.assertEqual(green.returncode, 0, green.stdout + green.stderr)
        self.assertFalse((workspace / "installed_check.py").exists())

    def test_manifest_rejects_ambiguous_or_escaping_entries(self):
        self.manifest["tasks"].append(dict(self.manifest["tasks"][0]))
        self.save_manifest()
        with self.assertRaisesRegex(ValueError, "unique"):
            load_tasks(self.bank)
        self.manifest["tasks"].pop()
        self.manifest["tasks"][0]["grade"]["files"] = {"check.py": "../escape.py"}
        self.save_manifest()
        with self.assertRaisesRegex(ValueError, "inside"):
            load_tasks(self.bank)

    def test_identity_tracks_inputs_and_grader_but_not_measurements(self):
        initial = load_task("repair", self.bank).fingerprint()
        self.manifest["tasks"][0]["baseline"] = self.measured()
        self.save_manifest()
        self.assertEqual(initial, load_task("repair", self.bank).fingerprint())
        self.manifest["tasks"][0]["grade"]["args"].append("changed")
        self.save_manifest()
        with self.assertRaisesRegex(ValueError, "baseline differs"):
            load_task("repair", self.bank)
        self.manifest["tasks"][0]["baseline"] = None
        self.save_manifest()
        self.assertNotEqual(initial, load_task("repair", self.bank).fingerprint())
        self.manifest["tasks"][0]["grade"]["args"].pop()
        self.save_manifest()
        (self.bank / "tasks" / "repair" / "hidden" / "check.py").write_text("assert False\n")
        self.assertNotEqual(initial, load_task("repair", self.bank).fingerprint())

    def test_published_headroom_rejects_missing_trials_calls_and_cost_coverage(self):
        self.manifest["published"] = True
        self.save_manifest()
        with self.assertRaisesRegex(ValueError, "measured headroom"):
            load_tasks(self.bank)
        for change in [lambda b: b["runs"].clear(),
                       lambda b: b["runs"][0].update(provider_calls=0),
                       lambda b: b["runs"][0].update(cost_usd=None, known_cost_usd=None)]:
            baseline = self.measured()
            change(baseline)
            self.manifest["tasks"][0]["baseline"] = baseline
            self.save_manifest()
            with self.assertRaises(ValueError):
                load_tasks(self.bank)

    @unittest.skipUnless(os.name == "posix", "Harn launcher contract uses a POSIX executable fixture")
    def test_named_pairs_bind_grading_and_distinguish_unpriced_from_zero(self):
        (self.bank / "tasks/repair/hidden/check.py").write_text(
            "from pathlib import Path\nPath(Path('grade-observation-path').read_text()).write_text('ran\\n')\n"
            "from solution import value\nassert value == 7\n")
        for name in ["task_bank.py", "prepare.py", "grade.py", "pairs.harn", "bank.harn", "recording.harn"]:
            shutil.copyfile(STUDIO / name, self.bank / name)
        baseline = self.root / "baseline"
        baseline.mkdir()
        clean_tape = json.dumps({"kind": {"kind": "llm_call", "call_index": 1}}) + "\n"
        (baseline / "run.tape").write_text(clean_tape)
        (baseline / "studio-run.json").write_text(json.dumps({
            "task": "Set the exported value to seven.", "model": "fixture",
            "flags": {"verify_command": "false"},
        }))
        (baseline / "studio-task.json").write_text(json.dumps({
            "schema": "burin.studio_recorded_task.v1", "task": "repair",
            "fingerprint": load_task("repair", self.bank).fingerprint(),
        }))
        edits = self.root / "edits.json"
        edits.write_text(json.dumps([{
            "template_uri": "fixture", "template_revision": "v1", "line": 1, "column": 1,
            "original": "before", "replacement": "before bank-marker", "activation": "origin",
        }]))
        fake = self.root / "fake branches"
        fake.write_text("""#!/usr/bin/env python3
import json
from pathlib import Path
import sys
args=sys.argv[1:]
def option(name): return args[args.index(name)+1]
assert '--task' not in args
if '--dry-run' in args:
 assert '--record-tape' not in args
 print(json.dumps({'schema':'burin.studio_branch_plan.v1','planned':{'live_after_calls':0,'first_live_call':1}}))
 raise SystemExit(0)
out=Path(option('--record-tape'));out.mkdir()
scenario=out.parent.name
assert '--verify-command' not in args
treated='--prompt-edits' in args
check_passed=treated and scenario.startswith('check-')
if scenario == 'startup-refusal' and not treated:
 print(json.dumps({'error':'fixture startup refusal'}))
 raise SystemExit(1)
if scenario == 'overlap':
 parent=Path(__file__).parent
 if treated:
  with (parent/'treatment-ready').open('w') as ready: ready.write('ready')
  with (parent/'control-ready').open() as ready: assert ready.read() == 'ready'
 else:
  with (parent/'treatment-ready').open() as ready: assert ready.read() == 'ready'
  with (parent/'control-ready').open('w') as ready: ready.write('ready')
budget_only=scenario == 'control-budget-only' and not treated
if not treated: assert option('--live-after') == '0'
with Path(__file__).with_name('branch-calls').open('a') as log: log.write('call\\n')
workspace=out/'workspace';workspace.mkdir()
(workspace/'grade-observation-path').write_text(str(workspace/'hidden-grade-started'))
(workspace/'solution.py').write_text('value = '+('7' if treated or scenario=='changed-checks' else '0')+'\\n')
if scenario=='changed-checks' and not treated:
 (Path(__file__).parent/"bank with ' quote"/'tasks/repair/hidden/check.py').write_text('from solution import value\\nassert value == 9\\n')
(out/'run.tape').write_text(json.dumps({'type':'header'})+'\\n' if budget_only else json.dumps({'kind':{'kind':'llm_call','call_index':1,'request':{'text':'bank-marker' if treated else 'original'}}})+'\\n')
close={'status':'skipped'} if scenario=='skipped-close' else {'status':'failed','reason':'fixture close refused'} if scenario=='failed-close' or (scenario=='control-close-failed' and not treated) else {'status':'closed'}
report={'end_reason':'incomplete' if budget_only else 'completed','terminal':{'kind':'policy_budget' if budget_only else 'provider_error' if scenario=='provider-error' else 'natural'},
 'session_close':close,
 'usage':{'total_cost_usd':0.0 if scenario=='measured-zero' else None,'total_known_cost_usd':0.0 if scenario=='measured-zero' else 0.02,'llm_calls':0 if budget_only else 1},
 'studio':{'workspace':str(workspace),'planned':{'live_after_calls':0,'first_live_call':1},
 'branch':{'live_calls':0 if scenario=='no-live' else 1,'served_calls':0},
 'check':{'command':'false','status':'passed' if check_passed else 'failed','exit_code':0 if check_passed else 1}}}
if scenario=='missing-close': report.pop('session_close')
print(json.dumps(report))
""")
        fake.chmod(0o700)
        os.mkfifo(self.root / "treatment-ready")
        os.mkfifo(self.root / "control-ready")
        harn = ROOT / "Sources/BurinCore/Resources/bin/harn"
        base_command = [str(harn), "run", "--no-sandbox", str(self.bank / "pairs.harn"), "--",
                        "--from", str(baseline), "--task", "repair", "--edits", str(edits),
                        "--pairs", "1", "--burin", str(fake)]
        original_check = (self.bank / "tasks/repair/hidden/check.py").read_text()
        for scenario in ["overlap", "startup-refusal", "unknown-cost", "measured-zero", "no-live", "provider-error", "control-budget-only", "recorded-no-verifier", "failed-close", "skipped-close", "missing-close", "control-close-failed", "changed-checks"]:
            recipe = {"task": "Set the exported value to seven.", "model": "fixture", "flags": {"verify_command": "false"}}
            if scenario == "recorded-no-verifier":
                recipe["flags"]["verify_command"] = None
            (baseline / "studio-run.json").write_text(json.dumps(recipe))
            out = self.root / scenario
            child = subprocess.run(base_command + ["--out", str(out)], cwd=ROOT,
                                   capture_output=True, text=True, timeout=30)
            if scenario == "changed-checks":
                self.assertNotEqual(child.returncode, 0, child.stdout + child.stderr)
                self.assertIn("task definition changed", child.stderr)
                self.assertFalse((out / "summary.json").exists())
                (self.bank / "tasks/repair/hidden/check.py").write_text(original_check)
                continue
            def gradable(arm):
                return scenario not in ("failed-close", "skipped-close", "missing-close") and not (
                    scenario in ("control-close-failed", "startup-refusal") and arm == "control")
            for arm in ("treatment", "control"):
                marker = out / f"pair-1-{arm}" / "workspace" / "hidden-grade-started"
                self.assertEqual(marker.exists(), gradable(arm),
                                 f"hidden grader ran without confirmed closure: {scenario}/{arm}")
                if gradable(arm): self.assertEqual(marker.read_text(), "ran\n")
                self.assertEqual((out / f"pair-1-{arm}.grade.log").exists(), gradable(arm))
            eligible = scenario not in ("startup-refusal", "no-live", "provider-error", "control-budget-only", "failed-close", "skipped-close", "missing-close", "control-close-failed")
            self.assertEqual(child.returncode, 0 if eligible else 1, child.stdout + child.stderr)
            summary = json.loads((out / "summary.json").read_text())
            if scenario == "startup-refusal":
                control = summary["pairs"][0]["control"]
                self.assertEqual(control["status"], "refused")
                self.assertFalse(control["tape_present"])
                self.assertEqual(control["edit_calls"], [])
            self.assertGreaterEqual(summary["pairs"][0]["wall_s"], 0)
            self.assertNotEqual(summary["pairs"][0]["treatment"]["workspace"],
                                summary["pairs"][0]["control"]["workspace"])
            self.assertEqual(summary["counted_pairs"], 1 if eligible else 0)
            if scenario == "control-budget-only":
                control = summary["pairs"][0]["control"]
                self.assertEqual(control["live_calls"], 1)
                self.assertEqual(control["recorded_live_calls"], 0)
                self.assertTrue(control["tape_present"])
            self.assertEqual(summary["paired_deltas"]["cost_usd"]["samples"], 1 if scenario == "measured-zero" else 0)
            self.assertEqual(summary["paired_deltas"]["cost_usd"]["mean"], 0 if scenario == "measured-zero" else None)
            if eligible:
                self.assertEqual(summary["paired_deltas"]["pass"]["deltas"], [1])
                self.assertEqual(summary["pairs"][0]["treatment"]["edit_calls"], [1])
                self.assertEqual(summary["pairs"][0]["control"]["edit_calls"], [])
            if scenario == "unknown-cost": self.assertIn("1 unpriced", child.stdout)
            self.assertFalse((out / "pair-1-treatment" / "workspace" / "installed_check.py").exists())
            self.assertEqual((out / "pair-1-treatment.grade.log").exists(), gradable("treatment"))
            self.assertEqual(summary["pass_by"], "grade")
        # Without --task, the run's own check decides: pairs runs no command of its own.
        (baseline / "studio-run.json").write_text(json.dumps(
            {"task": "Set the exported value to seven.", "model": "fixture", "flags": {"verify_command": "false"}}))
        visible = base_command[:base_command.index("--task")] + base_command[base_command.index("--task") + 2:]
        out = self.root / "check-decides"
        child = subprocess.run(visible + ["--out", str(out)], cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertEqual(child.returncode, 0, child.stdout + child.stderr)
        summary = json.loads((out / "summary.json").read_text())
        self.assertEqual(summary["pass_by"], "check")
        self.assertEqual(summary["paired_deltas"]["pass"]["deltas"], [1])
        self.assertEqual(summary["pairs"][0]["control"]["check"], "failed")
        self.assertFalse(list(out.glob("*.grade.log")))
        calls = fake.with_name("branch-calls").read_text()
        (baseline / "studio-run.json").write_text(json.dumps(
            {"task": "Set the exported value to seven.", "model": "fixture", "flags": {"verify_command": None}}))
        child = subprocess.run(visible + ["--out", str(self.root / "check-missing")], cwd=ROOT,
                               capture_output=True, text=True, timeout=30)
        self.assertNotEqual(child.returncode, 0)
        self.assertIn("the recording has no check", child.stderr)
        self.assertEqual(fake.with_name("branch-calls").read_text(), calls)
        for override in ["wrong-task", "stale-definition", "redacted-tape"]:
            (baseline / "run.tape").write_text(clean_tape)
            if override == "redacted-tape":
                (baseline / "run.tape").write_text(clean_tape + json.dumps({"kind": {"kind": "payload_redaction"}}) + "\n")
            recorded = {"schema": "burin.studio_recorded_task.v1", "task": "repair",
                        "fingerprint": load_task("repair", self.bank).fingerprint()}
            if override == "wrong-task": recorded["task"] = "another"
            if override == "stale-definition": recorded["fingerprint"] = "old"
            (baseline / "studio-task.json").write_text(json.dumps(recorded))
            command = base_command + ["--out", str(self.root / override)]
            child = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(child.returncode, 0)
            if override == "redacted-tape": self.assertIn("branch-blocked", child.stderr)
            self.assertEqual(fake.with_name("branch-calls").read_text(), calls)

    @unittest.skipUnless(os.name == "posix", "Harn launcher contract uses a POSIX executable fixture")
    def test_named_recording_uses_manifest_and_reports_hidden_failure(self):
        (self.bank / "tasks/repair/hidden/check.py").write_text(
            "from pathlib import Path\nPath(Path('grade-observation-path').read_text()).write_text('ran\\n')\n"
            "from solution import value\nassert value == 7\n")
        for name in ["task_bank.py", "prepare.py", "grade.py", "tasks.harn", "bank.harn", "recording.harn"]:
            shutil.copyfile(STUDIO / name, self.bank / name)
        fake = self.root / "fake burin"
        fake.write_text("""#!/usr/bin/env python3
import json
from pathlib import Path
import shutil
import sys
args=sys.argv[1:]
def option(name): return args[args.index(name)+1]
project=Path(option('--project'))
assert not (project/'hidden').exists()
assert not (project/'installed_check.py').exists()
assert option('--task') == 'Set the exported value to seven.\\n'
assert 'solution.value == 7' in option('--verify-command')
out=Path(option('--record-tape'));out.mkdir()
if option('--model') == 'fixture-startup-failure':
 print(json.dumps({'error':'model catalog unavailable','reason':'model_catalog_unavailable'}))
 raise SystemExit(1)
(out/'studio-run.json').write_text('{}')
(out/'run.tape').write_text('' if option('--model') == 'fixture-empty-tape' else json.dumps({'kind':{'kind':'llm_call','call_index':1}})+'\\n')
if option('--model') == 'fixture-redacted':
 with (out/'run.tape').open('a') as tape: tape.write(json.dumps({'kind':{'kind':'payload_redaction'}})+'\\n')
workspace=out/'workspace';shutil.copytree(project,workspace,ignore=shutil.ignore_patterns('.git'))
(workspace/'grade-observation-path').write_text(str(workspace/'hidden-grade-started'))
if option('--model') == 'fixture-pass' or option('--model').startswith('fixture-close-'): (workspace/'solution.py').write_text('value = 7\\n')
close={'status':'failed','reason':'fixture close refused'} if option('--model')=='fixture-close-failed' else {'status':'skipped'} if option('--model')=='fixture-close-skipped' else {'status':'closed'}
report={'studio':{'workspace':str(workspace)},'usage':{'total_provider_calls':1},'end_reason':'completed','session_close':close}
if option('--model')=='fixture-close-missing': report.pop('session_close')
print(json.dumps(report))
""")
        fake.chmod(0o700)
        harn = ROOT / "Sources/BurinCore/Resources/bin/harn"
        for model, want in [("fixture-pass", 0), ("fixture-fail", 1), ("fixture-redacted", 1)]:
            out = self.root / model
            child = subprocess.run([
                str(harn), "run", "--no-sandbox", str(self.bank / "tasks.harn"), "--",
                "--task", "repair", "--out", str(out),
                "--burin", str(fake), "--model", model,
            ], cwd=ROOT, capture_output=True, text=True, timeout=30)
            self.assertEqual(child.returncode, want, child.stdout + child.stderr)
            report = json.loads(child.stdout)
            self.assertEqual(report["task_bank"]["recording_exit_code"], 0)
            self.assertEqual(report["task_bank"]["grade_exit_code"], want)
            self.assertEqual(report["task_bank"]["branch_blocked"], model == "fixture-redacted")
            self.assertEqual(report["task_bank"]["payload_redactions"], int(model == "fixture-redacted"))
            recorded = json.loads((out / "studio-task.json").read_text())
            self.assertEqual(recorded["task"], "repair")
            self.assertEqual(recorded["fingerprint"], load_task("repair", self.bank).fingerprint())
            self.assertFalse((out / "workspace" / "installed_check.py").exists())
            self.assertEqual((out / "workspace" / "hidden-grade-started").read_text(), "ran\n")
        for model in ("fixture-close-failed", "fixture-close-skipped", "fixture-close-missing"):
            out = self.root / model
            child = subprocess.run([
                str(harn), "run", "--no-sandbox", str(self.bank / "tasks.harn"), "--",
                "--task", "repair", "--out", str(out), "--burin", str(fake), "--model", model,
            ], cwd=ROOT, capture_output=True, text=True, timeout=30)
            self.assertFalse((out / "workspace" / "hidden-grade-started").exists(),
                             f"recording grader ran without confirmed closure: {model}")
            self.assertNotEqual(child.returncode, 0, child.stdout + child.stderr)
            self.assertIn("session closure", child.stderr)
            self.assertFalse((out / "studio-task.json").exists())
            self.assertTrue((out / "headless-result.json").is_file())
        out = self.root / "empty-tape"
        child = subprocess.run([
            str(harn), "run", "--no-sandbox", str(self.bank / "tasks.harn"), "--",
            "--bank", str(self.bank), "--task", "repair", "--out", str(out),
            "--burin", str(fake), "--model", "fixture-empty-tape",
        ], cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(child.returncode, 0)
        self.assertFalse((out / "studio-task.json").exists())
        out = self.root / "startup-failure"
        child = subprocess.run([
            str(harn), "run", "--no-sandbox", str(self.bank / "tasks.harn"), "--",
            "--bank", str(self.bank), "--task", "repair", "--out", str(out),
            "--burin", str(fake), "--model", "fixture-startup-failure",
        ], cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(child.returncode, 0)
        self.assertFalse((out / "studio-task.json").exists())
        diagnostic = out / "headless-result.json"
        self.assertIn(str(diagnostic), child.stderr)
        self.assertEqual(json.loads(diagnostic.read_text())["reason"], "model_catalog_unavailable")
        prompt = self.bank / "tasks" / "repair" / "task.txt"
        check = self.bank / "tasks" / "repair" / "hidden" / "check.py"
        check.write_text(
            "from pathlib import Path\n"
            f"prompt = Path({str(prompt)!r})\n"
            "prompt.write_text(prompt.read_text() + 'Changed during grading.\\n')\n"
            "from solution import value\nassert value == 7\n"
        )
        out = self.root / "changed-during-grade"
        child = subprocess.run([
            str(harn), "run", "--no-sandbox", str(self.bank / "tasks.harn"), "--",
            "--task", "repair", "--out", str(out),
            "--burin", str(fake), "--model", "fixture-pass",
        ], cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(child.returncode, 0, child.stdout + child.stderr)
        self.assertIn("task definition changed", child.stderr)
        self.assertEqual(child.stdout.strip(), "")
        self.assertFalse((out / "studio-task.json").exists())
        self.assertTrue((out / "headless-result.json").is_file())


if __name__ == "__main__":
    unittest.main()
