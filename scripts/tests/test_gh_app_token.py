#!/usr/bin/env python3
"""Exercise the real wrapper, cache admission and bounded watcher with expiring tokens."""

import datetime
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
WRAPPER = Path(os.environ.get("APP_TOKEN_WRAPPER", ROOT / "scripts/gh-budget/gh-app-token"))
FAKE = '''#!/usr/bin/env python3
import datetime, json, os, pathlib, sys
root = pathlib.Path(os.environ["FIXTURE"])
if pathlib.Path(sys.argv[0]).name == "curl":
    sys.stdin.read()
    (root / "curl-args").write_text(json.dumps(sys.argv[1:]))
    if os.environ.get("FAIL_MINT"): sys.exit(22)
    (root / "minted").write_text("yes")
    print(json.dumps({"token":"renewed", "expires_at":(datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)).isoformat()}))
    sys.exit()
assert not any(name in os.environ for name in ("BURIN_CONTROL_APP_KEY_PATH", "BURIN_CONTROL_APP_ID", "BURIN_CONTROL_INSTALLATION_ID"))
n = int((root / "calls").read_text()) if (root / "calls").exists() else 0
(root / "calls").write_text(str(n + 1))
if os.environ.get("REFUSE") or os.environ.get("REVOKED") or (n and os.environ["GH_TOKEN"] == "original" and not os.environ.get("STABLE_TOKEN")):
    print("HTTP 403: refused" if os.environ.get("REFUSE") else "HTTP 401: expired", file=sys.stderr)
    sys.exit(1)
if not n and not os.environ.get("STABLE_TOKEN"):
    cache = root / "state/gh-app-token/installation-1.json"
    cache.write_text(json.dumps({"token":"original", "expires_at":"2000-01-01T00:00:00Z"}))
if os.environ.get("GH_DEBUG") == "api":
    print("< HTTP/2.0 200 OK\\n< X-Ratelimit-Limit: 5000\\n< X-Ratelimit-Remaining: 4999\\n< X-Ratelimit-Reset: 2000000000\\n< X-Ratelimit-Resource: core\\n", file=sys.stderr)
if "/jobs?" in sys.argv[2]:
    count = 0 if os.environ.get("EMPTY") else 1
    print(json.dumps([{"total_count":count, "jobs":[{"id":1, "name":"fixture", "status":"completed", "conclusion":"failure" if os.environ.get("RED") else "success"}][:count]}]))
else:
    print(json.dumps({"id":123, "head_sha":"a"*40, "run_attempt":1, "status":"completed" if n >= 2 else "in_progress", "conclusion":"failure" if os.environ.get("RED") else "success"}))
'''


class AppTokenTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="gh-app-token-test-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        for name in ("gh", "curl"):
            executable = self.root / name
            executable.write_text(FAKE)
            executable.chmod(0o755)
        key = self.root / "key"
        with key.open("wb") as output:
            subprocess.run(["openssl", "genrsa", "1024"], stdout=output, stderr=subprocess.DEVNULL, check=True)
        key.chmod(0o600)
        cache = self.root / "state/gh-app-token/installation-1.json"
        cache.parent.mkdir(parents=True)
        cache.write_text(json.dumps({"token": "original", "expires_at":
            (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=6)).isoformat()}))
        cache.chmod(0o600)
        self.env = {"PATH": f"{self.root}:{os.environ['PATH']}", "FIXTURE": str(self.root),
                    "HOME": str(self.root), "XDG_STATE_HOME": str(self.root / "state"),
                    "BURIN_CONTROL_APP_ID": "1", "BURIN_CONTROL_INSTALLATION_ID": "1",
                    "BURIN_CONTROL_APP_KEY_PATH": str(key)}

    def run_wrapper(self, *command, **environment):
        return subprocess.run([str(WRAPPER), "--", *command], env=self.env | environment,
                              text=True, capture_output=True, timeout=15)

    def watch(self, **environment):
        return self.run_wrapper("gh", "run", "watch", "123", "--repo", "burin-labs/fixture",
                                "--interval", "1", "--exit-status", **environment)

    def test_read_only_mint_is_narrowed_and_cached_apart(self):
        # The token control hands a worker host can read and nothing else, and
        # never replaces the full token other callers share.
        result = subprocess.run([str(WRAPPER), "--read-only", "--", "true"], env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        arguments = json.loads((self.root / "curl-args").read_text())
        body = json.loads(arguments[arguments.index("-d") + 1])
        self.assertEqual(body, {"permissions": {"contents": "read", "pull_requests": "read", "metadata": "read"}})
        self.assertTrue((self.root / "state/gh-app-token/installation-1-read.json").exists())
        self.assertEqual(json.loads((self.root / "state/gh-app-token/installation-1.json").read_text())["token"], "original")

    def test_fixed_child_reproduces_expiry_and_polls_renew(self):
        child = self.root / "child"
        child.write_text('#!/bin/sh\ngh api run\nexec gh api run\n')
        child.chmod(0o755)
        old = self.run_wrapper(str(child))
        self.assertEqual(old.returncode, 1)
        self.assertIn("HTTP 401", old.stderr)
        self.setUp_cache()
        result = self.watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("jobs=1 pending=0 [] failing=0 []", result.stdout)
        self.assertIn("workflow success", result.stdout)
        self.assertEqual((self.root / "calls").read_text(), "4")
        self.assertTrue((self.root / "minted").exists())
        self.assertNotIn("renewed", result.stdout + result.stderr)

    def setUp_cache(self):
        (self.root / "calls").unlink()
        cache = self.root / "state/gh-app-token/installation-1.json"
        cache.write_text(json.dumps({"token":"original", "expires_at":
            (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=6)).isoformat()}))

    def test_failed_refresh_and_permission_refusal_are_monitoring_failures(self):
        for variable in ("FAIL_MINT", "REFUSE", "REVOKED", "EMPTY"):
            with self.subTest(variable=variable):
                result = self.watch(**{variable: "1"})
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("monitoring failed", result.stderr)
                self.assertNotIn("workflow success", result.stdout)
                if variable in ("REFUSE", "REVOKED"):
                    self.assertEqual((self.root / "calls").read_text(), "1")
                    self.assertFalse((self.root / "minted").exists())
                self.setUp_cache()

    def test_workflow_failure_is_distinct(self):
        result = self.watch(RED="1")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("failing=1 ['fixture']", result.stdout)
        self.assertIn("workflow failure", result.stdout)
        self.assertNotIn("monitoring failed", result.stderr)

    def test_installed_symlink_and_optional_exit_status(self):
        link = self.root / "gh-app-token"
        link.symlink_to(WRAPPER)
        result = subprocess.run([str(link), "--", "gh", "run", "watch", "123", "--repo",
                                 "burin-labs/fixture", "--interval", "1"],
                                env=self.env | {"RED": "1"}, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("workflow failure", result.stdout)

    def test_status_changes_bypass_installed_read_cache(self):
        real = self.root / "real-gh"
        (self.root / "gh").rename(real)
        (self.root / "gh").symlink_to(ROOT / "scripts/gh-budget/gh")
        result = self.watch(STABLE_TOKEN="1", GH_BUDGET_REAL_GH=str(real),
                            GH_BUDGET_STATE_DIR=str(self.root / "budget"),
                            GH_CONFIG_DIR=str(self.root / "empty-config"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("workflow success", result.stdout)
        self.assertEqual((self.root / "calls").read_text(), "4")
        self.assertFalse((self.root / "minted").exists())


if __name__ == "__main__":
    unittest.main()
