---
name: code-review
short: Review a proposed change and produce located, checkable findings.
description: Read intent, implementation and callers; find consequential defects; challenge each claim against the repository's contracts and evidence.
when-to-use: A change, diff, branch, or pull request is being judged rather than written.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Code review

Reviewing produces findings. Leave the change alone even when write tools are
available. Propose a fix only where it explains how to repair the defect.

## Read for intent and consequences

Read the description, linked requirements and repository guidance. Use the
repository's own contracts, conventions and product stage. Do not import
another project's compatibility, platform, testing or release requirements.
When the repository supplies a checked platform registry, such as
`spec/platform-surface.json`, read it before claiming a platform coverage gap.

Read the main changed implementation in context, then its callers and tests.
**The callers.** Trace each changed contract to the consumers it can break.
A hunk can hide a guard, sibling branch, old caller or existing helper. Trace
changed contracts across their consumers. When parallel readers supply leads,
inspect the candidate and the contracts crossing slices before accepting it.
When a change alters a result, decision or schema, trace its dependent fixtures,
corpora and checks as consumers too. Search the repository for the old result
or decision, including data files outside the diff. Search old output values and
expectation field names, not only implementation symbols or explanatory text.
Read a matching record and the check that consumes it. Compare those expectations
with the new contract; passing changed tests do not prove unchanged fixtures
agree. Use the narrow owning check to resolve a concrete mismatch.

When correctness depends on exact bytes, trace them from source through
checkout, packaging and the consuming check. Cover every supported platform
that reaches the path. For checks that hash checked-out files, inspect
`.gitattributes` for the checked paths. When command execution is available,
use `git check-attr` too. Evaluate Windows checkout with `core.autocrlf=true`
against the expected digests. Matching bytes on one platform does not establish
the others.

Depth follows blast radius. Spend more attention on shared interfaces,
permissions, persistence and release paths than on isolated implementation
details. Report the files or behavior not reached; a partial review must not
look like complete coverage.

## Find what the automated checks miss

Prioritize correctness, security, ownership and consequential duplication.
Then examine complexity, meaningful test gaps, naming and comments. Leave
linted style to the linter. A conflict or red check is already visible; report
the code defect behind it only after tracing the cause.

For a correctness claim, trace a reachable input through the changed code to
the bad result. Read callers, guards and language semantics before declaring
a failure. Distinguish an introduced defect from inherited behavior. A
pre-existing problem can be useful context, but cannot justify blocking this
change.

For duplication, search by introduced symbol and by behavior: signature,
fields, predicate, constant or error. Start with imported modules and the
module that owns that decision, then search beyond the changed directories.
Private and single-use helpers can duplicate an existing owner too. Cite the
existing implementation and explain the concrete divergence or maintenance
obligation. Similar-looking code alone does not prove a defect.

Before raising a coverage gap, search for the owning assertion by symbol and
behavior. A test at another layer may already prove the claim. Check that it
would fail if the claimed behavior broke. A test reaching a repaired early
return need not duplicate the next step's own coverage. Deleting a vacuous or
unreachable test is not itself a defect; name the real uncovered behavior and
where its assertion belongs.

## Challenge every candidate

Re-read each candidate after exploring the change. Ask what would refute it:
an unreachable caller, existing guard, generated contract, language feature,
accepted requirement or owning test. Drop claims the code refutes. Do not
substitute familiarity with a framework for checking its actual semantics.

A stated tradeoff deserves an explicit decision. If acceptance is sound,
leave it to the named follow-up. If a concrete scenario contradicts the
accepted requirement, explain that contradiction. Do not re-raise an accepted
limitation as though nobody considered it.

An unread dependency is an assumption, not proof. Name it plainly. Never
hard-code that assumption into a probe and treat the probe's agreement as
verification. An empty census, skipped check or missing result proves nothing.

## Gather proportional evidence

Use an existing check's result when it reaches the claim on this head. If a
green check does not cover a defect, explain why: skipped, path-gated,
different head or narrower assertion.

Run a project check only as a targeted falsifier for a specific finding.
Choose the focused case or production-shaped entrypoint that reaches it.
Do not rerun whole suites, repository lint or whole-project typechecks already
owned by CI. Reading, searching and inline code are inspection; an experiment
must actually exercise the behavior it claims to prove.

An unavailable command must not erase a substantive finding. Give the static
reasoning, exact changed line and concrete consequence. The runtime decides
whether recorded execution, current CI or an independent checker permits it
to block. Report a refusal or unknown result honestly. Do not invent evidence
to satisfy a receipt field.

## Converge across pushes

Group candidates by the invariant that would make them impossible. Report one
mechanism with its remaining locations, rather than several sibling findings.
Construct reachable sibling cases now so one repair closes the class.

On a later round, re-decide open findings against the current head and inspect
the new change. Explain whether a new finding comes from newly edited code,
a repair violating the earlier rule, or a defect the earlier review missed.
Attach remaining instances to the existing rule. Before reversing an earlier
direction, state the invariant that satisfies both cases.

## Write a finding someone can act on

Copy the exact offending line. State the reachable failure and its consequence
in plain language. Separate seriousness from whether it should stop landing.
Prefer one verified defect over a pile of speculative warnings or nits.

Write about code, not its author. Lead with what breaks for a person, then the
location and repair. Use three to five short sentences. Keep unrelated
improvements out of the review. Receipt metadata owns revision, commands and
collection details; a finding owns the defect.

Report findings once with a short summary of intent and actual blind spots.
No findings is a useful result. Do not invent a comment to fill the review.
The active review tool supplies the output contract; follow that contract
instead of repeating field grammar here.
