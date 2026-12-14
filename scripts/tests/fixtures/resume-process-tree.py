"""Independent wrapper, evaluator, and workers for the SIGKILL test instrument."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

role, location = sys.argv[1:]
root = Path(location)
if role == "wrapper":
    evaluator = subprocess.Popen([sys.executable, __file__, "evaluator", location], start_new_session=True)
    evaluator.wait()
elif role == "evaluator":
    first = subprocess.Popen([sys.executable, __file__, "first", location], start_new_session=True)
    blocked = subprocess.Popen([sys.executable, __file__, "blocked", location], start_new_session=True)
    (root/".run-eval.lock").mkdir()
    (root/".run-eval.lock/evaluator_pid").write_text(str(os.getpid()))
    (root/"processes.json").write_text(json.dumps({"evaluator": os.getpid(), "first": first.pid, "blocked": blocked.pid}))
    while not (root/"receipt").exists():
        time.sleep(0.01)
    (root/"indexed").touch()
    first.wait()
    blocked.wait()
elif role == "first":
    while not (root/"release-first").exists():
        time.sleep(0.01)
    late = subprocess.Popen([sys.executable, __file__, "late", location], start_new_session=True)
    while not (root/"late-group").exists():
        time.sleep(0.01)
    (root/"receipt").touch()
    late.wait()
elif role == "late":
    (root/"late-group").write_text(str(os.getpgrp()))
    while True:
        time.sleep(1)
elif role == "blocked":
    (root/"blocked-group").write_text(str(os.getpgrp()))
    (root/"ready").touch()
    while True:
        time.sleep(1)
else:
    raise ValueError(role)
