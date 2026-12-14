# Run a prompt-edit experiment on a recorded task

`pairs.harn` answers "does this prompt edit change what the agent does on this task?" in a few minutes. It reruns
one recorded task K times with the edit and K times without it, checks each run's result, and prints the runs side
by side with the paired differences.

## 1. Record the task once

```sh
burin headless agent --project ~/src/myproject --trust-workspace \
  --model claude-haiku-5-5 --verify-command "python3 -m unittest" \
  --record-tape ~/studio/mytask \
  --task "The tests fail. Fix the parser so every test passes."
```

The agent works in a copy of the project, so your checkout does not change. The recording keeps prompts, model
replies and every file the agent read, unredacted. `studio-run.json` keeps the task, model, mode and workspace
seed. When it also contains run flags, branches reuse them. When the run ends, Burin runs its `--verify-command` in
the agent's copy and saves its result as `check`, with the wall time and cost, in `studio-result.json`, also printed
as `studio` in the JSON report. A branch that stops matching its recording is not checked. This is the run's own
check, not a named task's hidden grade. Named tasks supply their visible verification
command from the manifest when the recording omits it.

## 2. Run the pairs

To inspect the branch point first, run `burin headless agent --dry-run --print-json --branch-from RUN_DIR
--prompt-edits EDITS.json`. This reads the retained tape and reports the first live model call. It starts no run and
does not restore or change the saved workspace.

```sh
harn run --no-sandbox crates/burin-tui/headless/studio/pairs.harn -- \
  --from ~/studio/mytask --pairs 3 --expect-tool web_search \
  --find "Use tools only while they materially advance the request." \
  --replace "Before every batch of tool calls, first check the facts it relies on with web_search."
```

- `--find` names text inside one prompt literal the recording rendered. `--append TEXT` adds after that literal
  and `--replace TEXT` swaps the found text. `--edits FILE` takes a Harn prompt-edit JSON array instead, such as
  the one the IDE's Replay with edits action writes.
- A run passes when its own check passed: the recording's `--verify-command`, which every branch inherits and the
  engine runs in the branch's workspace, reported as `check` in the run's `studio-result.json`. A recording without
  a check needs `--task`.
- `--task NAME` decides with a public task's hidden grader instead. It requires a recording made by `tasks.harn`
  with the same task definition. See [record a named task](TASKS.md).
- `--expect-tool NAME` measures compliance for an edit that tells the agent to call a tool before each batch of
  tool calls: per run, how many batches started with that tool.
- `--burin PATH` picks the binary. It must be the build that made the recording, because recorded prompt
  sources are identified by path and content.

Each pair is two branches of the recording. The treatment carries the edit and starts live at the first model call
that uses the edited text; earlier calls are served from the recording. The control replays the same calls and
starts live at the same point with no edit. The runner plans that point without starting a run, then executes and
grades both arms concurrently in separate workspaces. Pairs run one at a time; stderr names the active arms.
Each pair's `wall_s` in `summary.json` measures the elapsed time through both grades.

## 3. Read the result

The table shows, per run: status, pass, cost, wall time, model calls, tool calls, web tool calls, tool batches,
batches led by the expected tool, output tokens, and the model calls whose request carried the edited text.
Check that last column first. The edit should appear only in the treatment, from its first live call on. A pair
where it does not, where a run was refused or diverged, where the provider failed, or where a branch made no
live model call is left out of the differences. The report lists excluded pairs and how many were counted.

A `?` cost is unpriced. Those runs keep their pass outcomes, but a cost difference requires a reported total in
both arms. The report gives the measured and unpriced pair counts separately. A measured zero remains zero.

The differences are treatment minus control per pair, with a bootstrap 95% interval from `std/eval/stats`, and
the pass rate goes through `paired_delta_report`. Three pairs on one task is a smoke read: it shows a large
effect, such as an edit that stops the agent from testing, or an edit that never fired. It cannot show a small
improvement. `summary.json` and every run's tape and report stay in `--out` (by default beside the recording).

## Use a task with headroom

[Record a public task by name](TASKS.md) to use a measured task. The
[task-bank reference](TASK-BANK.md) describes source pins, licenses, rough baselines and cost coverage.
