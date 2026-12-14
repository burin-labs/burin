# zig-test r2 N=1 — verify sequence (run 20260717-030900-d5c9d4f9-d93)

Replays the four completed verifies of the live rung-2 zig N=1 canary with their
original `emitted_at_ms` values (first/last event bounds preserved). The trial's
raw artifacts live in a gitignored, routinely-cleaned directory; this fixture is
the durable record.

The sequence pins two defects this metric shipped with and then fixed:

1. **Codeless-toolchain conflation** — zig renders no `[Exxx]` codes and its
   compile-failure output carries the same `Test result: 132 passed, 0 failed`
   line every time, so the pre-fix signature hashed all four verifies equal
   (1 distinct) although they report errors at THREE different locations
   (548:10 → 548:17 → 550:32 → 550:32). The positional-diagnostic signature
   part reads them as three states: the model was progressing, then stalled.
2. **Stuck/tail double-count** — the run ENDS in its non-progressing streak
   (v3 and v4 identical, run cut 0.4s after v4). A change-anchored tail spanned
   the same seconds the stuck term already counted and reported 60% wasted in a
   run whose verify-covered span could support at most half that. The tail is
   now the unverified span after the LAST verify, so the two terms partition.
