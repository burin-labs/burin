#!/usr/bin/env python3
"""Offline native-launch contract for calibration's model-visible inputs."""
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
assert args[args.index("--timeout") + 1] == "2700"
answer = "hidden-answer-defect-present"
assert answer not in json.dumps(args)
assert answer not in str(Path.cwd())
for name in ["REVIEW_CONTEXT_CENSUS", "BURIN_REVIEW_CONTEXT_FIXTURE"]:
    assert answer not in os.environ[name]
assert answer not in Path(".extracted").read_text()
assert Path("source.txt").read_text() == "reviewed source\n"
diff = Path(args[args.index("--from-diff") + 1])
assert diff.parent == Path.cwd()
assert "+reviewed source" in diff.read_text()
prior = Path(args[args.index("--review-prior-findings") + 1])
assert prior.is_file() and prior.parent == Path.cwd()
assert Path(os.environ["BURIN_REVIEW_CONTEXT_FIXTURE"]).is_file()
receipt = Path(args[args.index("--receipt") + 1])
receipt.write_text(json.dumps({"findings": [], "resolutions": []}) + "\n")
print(json.dumps({"completed": True, "usage": {"cost_usd": 0.01}, "input_census_reached": True,
                  "source_root": str(Path.cwd().parent)}))
