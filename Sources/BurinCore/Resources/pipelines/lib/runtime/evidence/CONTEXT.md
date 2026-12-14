# Execution evidence

Execution evidence records what agent work changed and what a check established.
Completion and recovery policies make decisions from that evidence.

## Language

**Observation**: A tool's record of a completed write, a command result, or an already satisfied goal. An assistant's claim alone does not count.

**Source version**: The source and build files a check applies to. A later source write makes an earlier pass stale.

**Declared check**: The command chosen to check the task.

**Accepted check**: A check that the current rules accept for the changed work. The declared check is one possible accepted check.

**Pending check**: A command that started but has no final result yet. Starting a command proves neither success nor failure.

**Evidence status**: Whether a record proves a fact, makes an invalid claim, or supplies no fact. An invalid claim differs from a missing record.

**Unreadable saved results**: A saved batch that fails its typed read. Remove the bad batch, keep a rejection until session reset, and stop with a clear recovery message. A later pass or retry limit cannot erase the rejection.

**Pending observation**: A tool result seen by the rules before it is saved in session history. Saving a result does not create a second result.

**Check progress**: The history of failed checks and changes in their errors. A source write makes a pass stale but does not erase past failures.
