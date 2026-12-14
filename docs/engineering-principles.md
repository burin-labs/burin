# Engineering principles

Burin and Harn should converge into one understandable product without giving
up the ambition required to make agentic software genuinely useful.

## Ambitious outcomes, boring seams

Keep the durable outcome large. Make the implementation understandable by
placing complexity behind a small interface owned by a deep module. Reject
pass-through wrappers, duplicated policy, and speculative abstraction.

"Simpler" is an ownership question:

- Which module should own this behavior?
- Which interface should every caller use?
- Which copies can be deleted?
- Which check prevents them from returning?

It is not a reason to remove the difficult parts of the user experience.

## One product, one semantic owner

Harn owns orchestration, lifecycle, transcripts, replay/eval primitives,
lineage, capability policy, and protocol vocabulary. Burin owns native
interaction, editor facts, approval presentation, concrete mutations,
undo/redo, and product persistence.

IDE, TUI, and headless are native projections of that contract. They may
render differently, but they must not independently define scheduling,
completion, permissions, controls, or recovery.

## Canonical path before option surface

Make the default workflow discoverable and complete before adding alternative
entry points. A launch-worthy path answers:

1. What will happen?
2. What is happening now?
3. How do I stop or steer?
4. How does it recover?
5. What happened, and what evidence supports the result?

The path should demonstrate Burin's central value in about a minute with
production-shaped packaging and no hidden setup.

## Structure over prompt luck

Use typed commands, registries, lifecycle events, generated projections,
closed errors, durable receipts, and current-source drift checks. Prompts can
teach judgment; they must not be the only enforcement for authority, recovery,
or cross-surface parity.

Treat control words as events. Recovery belongs in the harness. Completion is a
state supported by evidence, not reassuring prose.

## Evidence follows the claim

Name the claim and a plausible falsifier before choosing a test.

- Contract claim: inspect and check the owning schema or registry.
- Deterministic behavior: test through the owning interface.
- Product behavior: exercise the canonical path.
- Liveness: observe progress, interruption, recovery, and terminal state.
- Stochastic quality: use repeated trials and a calibrated grader.
- Accessibility: verify keyboard, focus, labels, contrast, and reduced motion.
- Performance/economics: measure representative distributions and ceilings.

A screenshot, spinner, test count, or one excellent transcript supports a
narrow claim only. Report the evidence, what it falsifies, and known blind
spots.

A coverage gate that checks a list must not use that same list to decide what
exists. Use an authoritative registry or structural scan to find candidates,
and fail when a candidate is neither recognized nor deliberately excluded. If
this check cannot be automated, keep a dated, attributed census next to the
gate. State what the census can see and rerun it when the matching rules change.
A green result proves coverage only within that stated scope.

## A test owns the preconditions it depends on

A test that depends on an unstated environmental precondition passes or fails
for reasons unrelated to what it claims to check, and reveals it only when the
environment changes underneath it. Three landed in one session, in unrelated
subsystems:

- Process environment. A test module kept a private copy of its crate's
  environment guard that saved and restored faithfully but took no lock. A
  store path one test published leaked into a sibling, which then took the file
  branch instead of the keychain branch and accepted the write it exists to
  refuse.
- Filesystem timestamp resolution. A test wrote two files back to back and
  assumed the second landed in a later tick. It held on macOS and failed on
  Linux the first time it ran there, when both writes shared one timestamp.
- Machine speed. A subprocess assertion carried a hand-set 30 second budget
  that a hosted runner met and a self-hosted runner did not.

Own the state, pin the state, or size the budget to the slowest supported
environment. The three remedies are not interchangeable, so naming the class
must not imply a shared fix. In particular, filtering one known informational
line out of a stream treats a symptom and leaves the next line to break it.

The class recurs when it is fixed case by case. The same crate had already hit
it once: a payload test resolved a state root from `HOME` while a concurrent
test unset it, and it was fixed by giving that one test the lock. That left the
duplicate unlocked guard in place for the next module to reach for, which is
the first instance above. Both were found first on a self-hosted runner,
because more cores mean more interleaving, not because the host differs.

So give process-global state one owner per test binary and enforce that
structurally. The defect arrives as a second private copy of a guard that
already exists, not as an obviously missing guard, so a review that asks
"is this guarded" will pass it, and a fix that guards the failing test will
hold until someone writes the next module.

Every instance of this class is invisible to a re-run. Re-running "fixes" all
of them, which is how they survive to be found much later, and is the concrete
reason flaky-test re-runs are not an accepted remedy here.

A suite that has never run in CI is untested, not passing. Wiring one in and
watching it fail immediately is the change working.

## Autonomy with immediate control

Within approved scope, agents should research, implement, verify, recover, and
ship without routine permission prompts. Pause for genuine ambiguity,
destructive or out-of-scope action, production impact, exceptional spend, or
new authority.

Stop and steer must take effect at their declared execution seam, preserve
enough durable state for takeover or resume, and emit an auditable result. Stop
ends the work. Steer, which a user may call a pivot, redirects it mid-flight, so
both halves count: the stale work has to end and the new direction has to be
taken up. A stand-down is a stop under another name. Pausing and resuming a turn
is not a user-facing control, so do not promise one.

## Convergence over surface-local polish

Prefer a change that removes an inconsistency class across projections over a
surface-only imitation. Class-killing work is in scope when it makes the
requested invariant structurally true; unrelated speculative cleanup is not.

Keep plain product vocabulary in the primary experience. Make deep traces and
protocol detail available for diagnosis without forcing users to understand
the implementation.

## Launch is an operational state

Implemented is not launch-ready. Launch includes the canonical path, errors and
recovery, accessibility, observability, bounded resources, permissions, docs,
migration decisions, production-shaped evidence, and support-ready receipts.

Ship means landed on the intended main branch with required post-merge or
release verification complete.
