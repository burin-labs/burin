"""Keep process-probe error classification covered on every CI platform."""

import errno
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

path = Path(__file__).resolve().parents[1] / "lib" / "build-slot-process-probe.py"
spec = importlib.util.spec_from_file_location("build_slot_process_probe", path)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class ProcessProbeTests(unittest.TestCase):
    def test_only_a_missing_process_is_absent(self):
        for error, expected in [(None, "present"), (errno.EPERM, "unknown"),
                                (errno.ESRCH, "absent"), (errno.EIO, "unknown")]:
            with self.subTest(error=error):
                failure = OSError(error, "probe") if error else None
                with patch.object(probe.os, "kill", side_effect=failure):
                    self.assertEqual(probe.process_state(123), expected)


if __name__ == "__main__":
    unittest.main()
