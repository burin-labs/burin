# Native signal delivery

`MonitorSession` binds Harn's `signal_dispatch` API to the canonical store captured
by the receiving local runtime. The TUI uses its existing ACP event loop to poll
it while the session is idle or busy. Remote sessions do not inspect local state.
The desktop binds the same adapter through generated native bindings to the
actual workspace runtime's captured roots. Its receiver persists across settled
turns while that runtime remains reusable; it does not guess a session from
ambient state before a runtime has attached.

The acceptance order is:

1. Claim the eligible Harn inbox batch.
2. Append its full payload to the receiving session's canonical journal, using
   the normal redaction and change-notification hooks.
3. Accept the inbox claim.
4. Keep accepting and combining output while the session runs tools or a turn.
5. Once idle, reserve a durable wake timestamp and include the bounded, escaped
   preview in an ordinary monitor prompt.
6. After successful typed prompt completion, record delivery for every original
   batch represented. User turn completion alone never settles monitor output.

Busy delivery is deliberately deferred until the active turn settles. Harn
0.10.181 routes ordinary reminder RPCs behind that turn; trying to inject one
would reach a closed bridge. This host does not turn external output into a
person-authored steer or replace the person's current task.

The `signals.dispatchIntervalSeconds` machine setting defaults to 60 (valid range
1–86400). Keep it unchanged when resuming an existing session: Harn refuses to
reconfigure an established dispatch scope. Harn controls first eligibility and
sustained burst pacing. A separate
journaled wake intent prevents restart recovery from creating model turns faster
than that interval. Polling and signal capture never engage the model themselves.
Pending journal batches are combined in capture order during recovery. Complete
output remains in the journal even when the 24,000-character preview is truncated.
Presentation identities include every original batch ID; typed prompt completion
settles only the immutable batch IDs actually supplied to that prompt.

Stopping a turn pauses monitor delivery. A subsequent person-authored prompt
recovers pending journal batches. A crash between model consumption and the
delivery marker can redeliver a batch; immutable batch IDs limit duplicates, but this is
at-least-once recovery rather than an exactly-once model execution guarantee.

The current implementation requires a Harn runtime exposing `signal_dispatch`;
the earlier 0.10.180 runtime does not provide it. Unit tests exercise real isolated
SQLite stores and deterministic timestamps without subprocess signal fixtures.
