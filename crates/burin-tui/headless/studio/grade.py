"""Grade a disposable copy, installing hidden checks only after the agent exits."""
import argparse
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
from prepare import support_files
from task_bank import BANK, load_task


def grade(task, workspace):
    root = task.root
    with tempfile.TemporaryDirectory(prefix="studio-grade-") as directory:
        project = Path(directory) / "project"
        shutil.copytree(workspace, project, ignore=shutil.ignore_patterns(".git", "target", "__pycache__", "node_modules"))
        support_files(task, project)
        for source, destination in task.grade["files"].items():
            relative = Path(destination)
            target = project / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / "hidden" / source, target)
        command = [task.grade["program"]] + [
            arg.replace("{hidden}", str(root / "hidden")).replace("{workspace}", str(project))
            for arg in task.grade["args"]
        ]
        child = subprocess.Popen(command, cwd=project, start_new_session=os.name == "posix")
        try:
            return child.wait(timeout=90)
        except subprocess.TimeoutExpired:
            if os.name == "posix":
                os.killpg(child.pid, signal.SIGKILL)
            else:
                child.kill()
            child.wait()
            print("Hidden checks exceeded 90 seconds", flush=True)
            return 124


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("task")
    parser.add_argument("--workspace", type=Path, default=Path.cwd())
    parser.add_argument("--bank", type=Path, default=BANK)
    args = parser.parse_args()
    raise SystemExit(grade(load_task(args.task, args.bank), args.workspace.resolve()))


if __name__ == "__main__":
    main()
