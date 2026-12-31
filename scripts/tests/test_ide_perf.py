#!/usr/bin/env python3
"""Checks that the performance rig cannot turn a missing measurement into a pass."""

import contextlib
import importlib.util
import io
import json
import random
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("ide_perf", Path(__file__).parent.parent / "perf/ide-perf.py")
ide_perf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ide_perf)


HOST = {"name": "mini", "display_points": [1920, 1080], "display_pixels": [3840, 2160], "refresh_hz": 60}


def result_file(folder, name, values, host=HOST):
    """`None` in `values` is an invalid trial."""
    trials = [{"trial": index, "scenarios": {"type": {
        "status": "invalid" if value is None else "valid", "reasons": ["the screen is locked"] if value is None else [],
        "samples": {}, "metrics": {} if value is None else {"key_to_screen_p50": value}}}}
        for index, value in enumerate(values)]
    path = Path(folder) / name
    path.write_text(json.dumps({
        "host": host, "app": {}, "keymap": "burin", "project": "p", "input": True, "highlighted": True, "summary": ide_perf.summarize(trials), "trials": trials}))
    return path


def compared(base, head, head_host=HOST):
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
        return ide_perf.compare(result_file(folder, "a.json", base), result_file(folder, "b.json", head, head_host))


class CompareTests(unittest.TestCase):
    def test_invalid_trials_are_reported_as_unmeasured_not_unchanged(self):
        result = compared([10.0] * 10, [None] * 6 + [10.0] * 4)
        self.assertEqual(result["rows"], [])
        self.assertIn("4 valid pairs", result["unmeasured"][0])

    def test_runs_on_different_displays_are_refused(self):
        result = compared([10.0] * 10, [30.0] * 10, {**HOST, "display_pixels": [1920, 1080]})
        self.assertEqual(result["rows"], [])
        self.assertIn("display_pixels", result["unmeasured"][0])

    def test_a_slowdown_is_flagged_with_its_size(self):
        rng = random.Random(3)
        base = [rng.gauss(30, 3) for _ in range(10)]
        row = compared(base, [value + rng.gauss(8, 2) for value in base])["rows"][0]
        self.assertEqual(row["verdict"], "worse")
        self.assertAlmostEqual(row["delta"], 8, delta=2)

    def test_a_shift_inside_the_same_build_noise_is_not_a_verdict(self):
        base = [30.0, 31.0, 30.5, 30.2, 30.8]
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
            result_file(folder, "base.json", base)
            result_file(folder, "head.json", [33.0, 28.0, 34.0, 27.5, 31.0])
            head = result_file(folder, "new.json", [value + 1 for value in base])
            old = Path(folder) / "base.json"
            self.assertEqual(ide_perf.compare(old, head)["rows"][0]["verdict"], "worse")
            self.assertEqual(ide_perf.compare(old, head, folder)["rows"][0]["verdict"], "within noise")

    def test_identical_builds_are_rarely_flagged(self):
        rng, flagged = random.Random(4), 0
        for _ in range(400):
            low, high = ide_perf.bootstrap([rng.gauss(0, 3) for _ in range(5)], rounds=1_000)
            flagged += low > 0 or high < 0
        # 5% nominal, at the fewest pairs `compare` accepts.
        self.assertLess(flagged / 400, 0.09)


class FrameTests(unittest.TestCase):
    def test_a_steady_scroll_has_no_hitches_and_a_stall_is_counted(self):
        frame = ide_perf.REFRESH_MS
        self.assertEqual(ide_perf.frame_metrics([frame] * 60, 1_000)["hitch_ms_per_s"], 0)
        stalled = ide_perf.frame_metrics([frame] * 54 + [frame * 6], 1_000)
        self.assertEqual(stalled["dropped_frames"], 5)
        self.assertAlmostEqual(stalled["hitch_ms_per_s"], 5 * frame)


class LibraryTests(unittest.TestCase):
    def test_a_changed_or_unrecorded_library_is_reported(self):
        old, new = ({"app": {"libraries": {"swift-tree-sitter": sha}}} for sha in ("08ef81e", "abc1234"))
        self.assertEqual(ide_perf.library_warnings(old, old), [])
        self.assertIn("swift-tree-sitter", ide_perf.library_warnings(old, new)[0])
        self.assertIn("not recorded", ide_perf.library_warnings({"app": {}}, {"app": {}})[0])


class HostTests(unittest.TestCase):
    def test_a_locked_or_ungranted_host_has_problems(self):
        state = {"has_session": True, "locked": True, "display_asleep": False, "refresh_hz": 60, "screen_recording": False, "accessibility": False}
        self.assertIn("the screen is locked", ide_perf.host_problems(state))
        self.assertIn("Screen Recording is not granted", ide_perf.host_problems(state))


if __name__ == "__main__":
    unittest.main()
