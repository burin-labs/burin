# wasted-time fixtures

`scala-feat-t4-events/` replays the verify sequence of trial `t4` of the
recorded scala-feat N=5 (`eval-scala-feat-20260717-011930-7fa358fc-bf5-t4`),
with the original `emitted_at_ms` offsets preserved.

It is checked in because **the original artifacts were deleted while that trial
was being analysed** — `.burin-evals` is gitignored and lives inside a shared
checkout, so any `git clean -xdf` erases it. Both rung-1 cells' raw events are
gone (zig first, then scala). This fixture is the surviving record of the
sequence, in the only form a clean cannot take.

t4 is the specimen worth keeping: it spends 207 of 438 seconds in verifier
states that do not move (three verifies at `147 passed, 4 failed`, then three at
a broken build), and then **passes**. It is simultaneously the most wasteful
trial in the set and the only successful one, which is why the metric is a cost
column and not a verdict.
