"""Prepare the pinned source and visible task files in a new directory."""
import argparse
from pathlib import Path
import shutil
import subprocess
from task_bank import BANK, load_task


def support_files(task, destination):
    destination = destination.resolve()
    for source, target in task.support_files.items():
        source_path = (task.bank / source).resolve()
        target_path = (destination / target).resolve()
        if not source_path.is_relative_to(task.bank) or not target_path.is_relative_to(destination):
            raise ValueError("support files must stay inside the bank and project")
        target_path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source_path, target_path)


def prepare(task, destination):
    if destination.exists():
        raise ValueError(f"destination already exists: {destination}")
    template = task.root / "project"
    source = task.source
    if source["kind"] == "fixture":
        shutil.copytree(template, destination)
        support_files(task, destination)
        return
    destination.mkdir(parents=True)
    for args in [["init", "-q"], ["remote", "add", "origin", source["url"]],
                 ["fetch", "-q", "--depth=1", "origin", source["commit"]],
                 ["checkout", "-q", "--detach", "FETCH_HEAD"]]:
        subprocess.run(["git"] + args, cwd=destination, check=True, timeout=120)
    observed = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=destination, text=True).strip()
    if observed != source["commit"]:
        raise ValueError("source checkout did not reach the pinned commit")
    shutil.copytree(template, destination, dirs_exist_ok=True)
    support_files(task, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("task")
    parser.add_argument("destination", type=Path)
    parser.add_argument("--bank", type=Path, default=BANK)
    args = parser.parse_args()
    prepare(load_task(args.task, args.bank), args.destination.resolve())


if __name__ == "__main__":
    main()
