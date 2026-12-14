# Public task-bank reference

`tasks.json` uses schema `burin.studio_task_bank.v1`. Each entry names a task, its language and license, source,
visible verification command, hidden grading command, optional support files, and rough baseline.

| Field | Meaning |
| --- | --- |
| `id` | Name accepted by `tasks.harn --task` and `pairs.harn --task`. |
| `source.commit` | Full Git SHA of the starting source, before the repair. |
| `source.fix_commit` | Public production fix that passed the task's checks. |
| `source.adaptation` | Changes to upstream checks or standalone API reproductions. |
| `verify` | Check supplied to the agent, run in its workspace. |
| `grade` | Native command and hidden-file mappings used in a separate workspace copy. |
| `baseline.model` | Model used for screening. Rates do not transfer automatically to other models. |
| `baseline.runs` | Four eligible outcomes, individual costs, provider-call counts and terminal results. |
| `baseline.recording` | Screened tape count, redaction event count, affected tape count and `branch_blocked` status. |
| `baseline.validated_task_fingerprint` | Current task definition covered by the baseline's evidence. A changed definition requires validation again. |
| `cost_usd` | Reported complete cost, or null when the total is unknown. |
| `known_cost_usd` | Reported cost lower bound when the total is unknown. |

Each retained task has four eligible trials, with one to three passes. These are rough screening rates, not
reliable success probabilities. Selection on four trials favors noisy apparent headroom. Repeating the trials
on another runtime, prompt or toolchain can produce a different rate.

Runs use separate project workspaces but share host load and persisted agent context. Source and direct
harness dependencies are pinned; host toolchains and transitive npm dependencies are not fully locked.

Provider failures are excluded and replaced; their costs remain in the calibration accounting. A completed
agent turn can fail the grader, and an unfinished turn can leave a passing workspace. Those are separate
fields. A missing total is never a measured zero. The provenance records identify the runtime artifact and
pipeline used for screening.

Every Git source is pinned to the parent of a public fix. Its checks were observed failing there and passing
with the corresponding production fix. Visible reproductions are examples; hidden checks cover the public
requirements and preserved behavior. These checks are public too, so the bank is unsuitable as an unseen
evaluation set. It contains no private evaluation cases or holdouts.

Upstream copyrights and licenses are copied into each task directory. Original fixtures use `tasks/LICENSE`.
Raw Studio tapes remain private artifacts and are not part of the public bank. A named recording saves
`studio-task.json`, binding the task name and content fingerprint. The fingerprint covers the definition,
visible and hidden files, support files and preparation/grading adapters; it excludes baseline measurements.

Tapes containing `payload_redaction` cannot be branched. An affected task keeps its headroom result and is
marked branch-blocked, with counts shown by `tasks.harn --list`. This describes the screened artifacts, not a
permanent restriction on the task: record again with a runtime that preserves those payloads. The pairs runner
checks the selected tape itself and refuses redacted recordings before starting model calls.

The pairs report preserves null costs and excludes only unpriced cost deltas. It still compares eligible pass
outcomes, lists excluded pairs, and exits nonzero if no pair has recorded model results after the replayed
prefix in both arms and an edit reaching only the treatment. Attempt counts can include calls refused before
provider admission, so they cannot establish a live outcome. It writes native check output beside each branch
as `<branch>.verify.log`.

Named pairs check the task fingerprint before and after each branch and after grading. A changed prompt,
check or grading adapter aborts the experiment instead of comparing arms graded against different inputs.
Named recordings also check after grading, before saving their task identity and reporting a result.
