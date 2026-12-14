"""The task manifest boundary and content identity used by preparation and grading."""
import argparse
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import re

BANK = Path(__file__).resolve().parent
SCHEMA = "burin.studio_task_bank.v1"


def relative_file(value):
    if not isinstance(value, str) or not value:
        raise ValueError("file mappings need nonempty relative paths")
    path = Path(value)
    if path.is_absolute() or ".." in path.parts:
        raise ValueError(f"file must stay inside its owner: {value}")
    return value


def file_map(value):
    if not isinstance(value, dict):
        raise ValueError("file mappings must be objects")
    return {relative_file(key): relative_file(target) for key, target in value.items()}


def validate_baseline(value):
    if value is None:
        return None
    runs = value.get("runs", [])
    if (value.get("rough") is not True or value.get("trials") != 4 or len(runs) != 4
            or not isinstance(value.get("model"), str) or not value["model"]):
        raise ValueError("a retained baseline needs four rough, model-specific trials")
    seen = set()
    for run in runs:
        trial = run.get("trial")
        if not isinstance(trial, int) or isinstance(trial, bool) or trial < 1 or trial in seen:
            raise ValueError("baseline trials need distinct positive indices")
        seen.add(trial)
        if (not isinstance(run.get("passed"), bool) or not isinstance(run.get("provider_calls"), int)
                or isinstance(run["provider_calls"], bool) or run["provider_calls"] < 1):
            raise ValueError("every baseline trial needs an outcome and reached provider calls")
        for key in ["cost_usd", "known_cost_usd"]:
            cost = run.get(key)
            if cost is not None and (isinstance(cost, bool) or not isinstance(cost, (float, int)) or not math.isfinite(cost) or cost < 0):
                raise ValueError("reported costs must be finite nonnegative numbers or null")
        if run.get("cost_usd") is None and run.get("known_cost_usd") is None:
            raise ValueError("an unknown total needs a reported cost lower bound")
    passed = sum(run["passed"] for run in runs)
    if passed not in (1, 2, 3) or value.get("passed") != passed or value.get("pass_rate") != passed / 4:
        raise ValueError("retained headroom must be one to three passes out of four")
    return value


@dataclass(frozen=True)
class Task:
    id: str
    language: str
    license: str
    source: dict
    verify: str
    grade: dict
    support_files: dict
    baseline: dict | None
    bank: Path

    @property
    def root(self):
        return self.bank / "tasks" / self.id

    def fingerprint(self):
        definition = dict(id=self.id, language=self.language, license=self.license,
                          source=self.source, verify=self.verify, grade=self.grade,
                          support_files=self.support_files)
        digest = hashlib.sha256(json.dumps(definition, sort_keys=True, separators=(",", ":")).encode())
        for path in sorted(self.root.rglob("*"), key=lambda item: item.relative_to(self.root).as_posix()):
            if path.is_file() and "__pycache__" not in path.parts:
                digest.update(path.relative_to(self.root).as_posix().encode() + b"\0" + path.read_bytes() + b"\0")
        for source in sorted(self.support_files):
            digest.update(source.encode() + b"\0" + (self.bank / source).read_bytes() + b"\0")
        for name in ["task_bank.py", "prepare.py", "grade.py"]:
            digest.update(name.encode() + b"\0" + (Path(__file__).resolve().parent / name).read_bytes() + b"\0")
        return digest.hexdigest()


def load_tasks(directory=BANK):
    directory = Path(directory).resolve()
    bank = json.loads((directory / "tasks.json").read_text())
    if bank.get("schema") != SCHEMA or not isinstance(bank.get("tasks"), list) or not bank["tasks"]:
        raise ValueError("expected a nonempty v1 task bank")
    tasks = {}
    for row in bank["tasks"]:
        task_id = row["id"]
        if not isinstance(task_id, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", task_id) or task_id in tasks:
            raise ValueError("task names must be unique lowercase identifiers")
        if row["language"] not in {"Python", "TypeScript", "Rust", "Go"}:
            raise ValueError(f"unsupported task language: {task_id}")
        for key in ["license", "verify"]:
            if not isinstance(row[key], str) or not row[key].strip():
                raise ValueError(f"{task_id}: {key} must be nonempty text")
        source = row["source"]
        if source.get("kind") == "git":
            if not re.fullmatch(r"[a-f0-9]{40}", source.get("commit", "")):
                raise ValueError(f"{task_id}: git sources need full commit SHAs")
            if not re.fullmatch(r"https://github.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", source.get("url", "")):
                raise ValueError(f"{task_id}: source must name an HTTPS GitHub repository")
        elif source.get("kind") != "fixture":
            raise ValueError(f"{task_id}: unsupported source kind")
        grade = row["grade"]
        if not isinstance(grade.get("program"), str) or not grade["program"]:
            raise ValueError(f"{task_id}: grading needs a program")
        if not isinstance(grade.get("args"), list) or not all(isinstance(arg, str) for arg in grade["args"]):
            raise ValueError(f"{task_id}: grading arguments must be strings")
        grade = dict(grade, files=file_map(grade.get("files", {})))
        task = Task(task_id, row["language"], row["license"], source, row["verify"], grade,
                    file_map(row.get("support_files", {})), validate_baseline(row.get("baseline")), directory)
        if bank.get("published") is True and task.baseline is None:
            raise ValueError(f"{task_id}: published tasks require measured headroom")
        for name in ["task.txt", "project", "hidden"]:
            if not (task.root / name).exists():
                raise ValueError(f"{task_id}: missing {name}")
        for name in task.support_files:
            if not (directory / name).is_file():
                raise ValueError(f"{task_id}: missing support file {name}")
        for name in task.grade["files"]:
            if not (task.root / "hidden" / name).is_file():
                raise ValueError(f"{task_id}: missing grading file {name}")
        if task.baseline is not None and task.baseline.get("validated_task_fingerprint") != task.fingerprint():
            raise ValueError(f"{task_id}: baseline differs from the current task definition; validate its evidence again")
        tasks[task_id] = task
    return tasks


def load_task(name, directory=BANK):
    tasks = load_tasks(directory)
    if name not in tasks:
        raise ValueError(f"unknown task {name!r}; choose one of: {', '.join(tasks)}")
    return tasks[name]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bank", type=Path, default=BANK)
    args = parser.parse_args()
    tasks = load_tasks(args.bank)
    print(json.dumps({"schema": SCHEMA, "tasks": [
        dict(id=task.id, language=task.language, license=task.license, verify=task.verify,
             fingerprint=task.fingerprint(), baseline=task.baseline) for task in tasks.values()
    ]}))


if __name__ == "__main__":
    main()
