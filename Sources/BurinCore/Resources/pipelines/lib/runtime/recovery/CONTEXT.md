# Turn recovery

Turn recovery chooses what the agent should do after a model turn or a loop limit.

## Language

**Next action**: The one chosen response to a turn: continue, give guidance, check again, change models, or stop.

**Stop request**: A rule's request to end the loop. A request may allow a bounded recovery attempt before it is accepted.

**Completion request**: A request to report the task finished. It still needs the task's completion proof.

**Recovery limit**: The remaining room for a particular recovery rule. A model change does not erase the limits of other rules.

**Repeated callback**: Another delivery of the same turn to the decision owner. It gets the chosen action without spending the recovery limit again.

**Progress record**: This turn's observed check result, failure counts, and progress credit. Recording it does not grant another check or change the model.

## Ownership

`turn.harn` chooses the next action for agent, workflow, and terminal callbacks.
`stop.harn` applies the recovery rules allowed by each stop source. A normal
finish request, repeated work, lack of progress, and a runtime limit keep their
own rules and limits. Time and token limits run before recovery that can spend
another check or change the model. Optional advice cannot replace a chosen
recovery action. Only ordinary turn guidance allows advice to replace it. This
permission is part of the typed action, so it does not depend on rule names or
message text.

Progress recording runs before the token rule so the soft token limit sees
work completed on the current turn. Model-hold changes and progress recovery
run after that limit. The progress rule keeps its existing counters and credit
rules; the turn owner controls when its chosen recovery may run.

`saved-action.harn` keeps the last choice within the active user turn or
workflow stage. A new scope prevents a reused session and iteration number
from receiving an earlier task's choice. This handles repeated delivery in the
running process. It does not recover a half-written choice after a process crash.
