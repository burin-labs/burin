"""Session identity and process custody controls for the cohort adapter."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "first-turn-prompts/interactive-turn.py"
SPEC = importlib.util.spec_from_file_location("first_turn_interactive", SCRIPT)
ADAPTER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ADAPTER)


class InteractiveControls(unittest.TestCase):
    def test_terminal_is_bound_to_original_request_after_steer(self):
        owner = ADAPTER.terminal_owner
        frames = [
            {"direction": "outbound", "frame": {"id": 1, "method": "session/prompt",
                "params": {"sessionId": "original"}}},
            {"direction": "outbound", "frame": {"id": 2, "method": "session/prompt",
                "params": {"sessionId": "original"}}},
            {"direction": "inbound", "frame": {"id": 2, "result": {"stopReason": "end_turn",
                "_meta": {"harn": {"terminal": {"kind": "natural"}}}}}},
        ]
        with self.assertRaises(ValueError):
            owner.resumed_terminal(frames, "original", 1)
        frames.append({"direction": "inbound", "frame": {"id": 1, "result": {
            "stopReason": "end_turn", "_meta": {"harn": {"terminal": {"kind": "natural"}}}}}})
        self.assertEqual(owner.resumed_terminal(frames, "original", 1)["kind"], "natural")
        with self.assertRaises(ValueError):
            owner.resumed_terminal(frames, "another-session", 1)

    def test_unreadable_or_wrong_schema_cannot_be_a_run(self):
        with patch.object(ADAPTER.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "missing")):
            with self.assertRaises(ValueError):
                ADAPTER.canonical_view(Path("harn"), Path("."), "missing")
        with patch.object(ADAPTER.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "{}", "")):
            with self.assertRaises(ValueError):
                ADAPTER.canonical_view(Path("harn"), Path("."), "wrong-schema")

    def test_mock_envelope_has_no_hosted_pin_and_uses_product_limit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / "project"
            project.mkdir()
            args = argparse.Namespace(model="unused", mock=root / "replay.jsonl",
                pipeline_root=None, harn=Path("/tmp/harn"), surface="tui")
            env = ADAPTER.configure(args, root, project)
            config = json.loads((root / "burin-home/config.json").read_text())
            self.assertNotIn("modelSelection", config)
            self.assertEqual(config["agent"]["spendingLimits"]["maxCostUsd"], 0.4)
            self.assertEqual(env["HARN_LLM_PROVIDER"], "mock")
            self.assertNotIn("ANTHROPIC_API_KEY", env)

    def test_owned_cleanup_preserves_unrelated_sibling_in_same_project(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = dict(os.environ, HARN_PROJECT_ROOT=str(root))
            argv = [sys.executable, "-c", "import time; time.sleep(60)", str(root)]
            sibling = subprocess.Popen(argv, cwd=root)
            active = None
            try:
                active = ADAPTER.terminal_owner.Terminal(argv, env, root, "owned", ADAPTER.process_owner)
                active.drain()
                active.close()
                active = None
                receipt = json.loads((root / "owned.cleanup.json").read_text())
                self.assertGreater(receipt["observed"], 0)
                self.assertEqual(receipt["pending"], 0)
                self.assertIsNone(sibling.poll(), "cleanup killed an unrelated process")
                self.assertIsNotNone(ADAPTER.process_owner.identity(sibling.pid))
            finally:
                if active is not None:
                    active.close()
                sibling.terminate()
                sibling.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
