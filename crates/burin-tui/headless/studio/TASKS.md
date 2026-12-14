# Use a public task for a prompt experiment

The bank contains tasks that Claude Haiku 5.5 sometimes solved in four separate runs. These are rough
screening rates, not reliable success probabilities or evidence that a prompt improves the agent. The task
definitions, source pins, licenses, verification commands and individual measurements live in `tasks.json`.

## Record a named task

Use a Burin build with Agent Studio recording and branching, its matching Harn binary, Git and Python 3.10 or
newer, plus a POSIX shell for pairs and Rust checks. Each task also needs its native tools: Python tasks use `uv`, TypeScript tasks use Node.js and npm, Rust
tasks use `rustc`, and Go tasks use Go. Source preparation and dependency installation need network access.
Provider credentials use Burin's normal environment configuration.

From the repository root:

```sh
harn run --no-sandbox crates/burin-tui/headless/studio/tasks.harn -- --list
harn run --no-sandbox crates/burin-tui/headless/studio/tasks.harn -- \
  --task py-indexed-sets --out ~/studio/indexed-sets --burin /path/to/burin
```

The launcher fetches the pinned starting commit, adds the visible reproduction, and records a run in a copied
workspace. The agent gets `task.txt` and `project/`; it never gets `hidden/`. After the run, the grader copies
the finished workspace elsewhere, restores the bank's checks, and runs them there. A failed hidden check gives
the launcher a nonzero exit status while preserving the recording. A failed run is still useful for an experiment.

`--model` defaults to `claude-haiku-5-5`, `--max-spend-usd` to `0.15`, and `--timeout` to `600` seconds. The spend
limit is a per-run soft limit. `--out` must be new. Keep recordings private: they contain unredacted prompts,
replies and file contents. Use the same Burin binary to record and branch.

## Compare a prompt edit

```sh
harn run --no-sandbox crates/burin-tui/headless/studio/pairs.harn -- \
  --from ~/studio/indexed-sets --task py-indexed-sets --pairs 3 \
  --find "Use tools only while they materially advance the request." \
  --append " Before finishing, check the edge cases implied by the task." \
  --burin /path/to/burin
```

`--task` selects the manifest's hidden grader for both arms. It refuses a recording of a different task or a
changed task definition before starting a branch. Branches still run the recorded visible check, reported as
`check`; the hidden grader decides the experiment's pass result.

Inspect the pairs runner's edit-call counts before reading its differences. An edit must reach the treatment
and be absent from the control. A few pairs on one task are a smoke read, not a convergence result. See the
[runner how-to](README.md) for prompt selection, controls and output fields.

## Inspect or grade without a model

```sh
python3 crates/burin-tui/headless/studio/prepare.py py-indexed-sets /tmp/indexed-sets
python3 crates/burin-tui/headless/studio/grade.py py-indexed-sets --workspace /tmp/indexed-sets
```

Preparation requires a new destination. The starting workspace should fail. After a correct fix, the same
grader should pass. Grading restores hidden tests in a temporary copy and leaves the supplied workspace alone.
Rust checks compile the small library and standalone public API tests directly into a temporary directory;
they do not build Burin or share a Cargo target directory.

See the [task-bank reference](TASK-BANK.md) for measurement fields, source controls, licenses and limitations.
