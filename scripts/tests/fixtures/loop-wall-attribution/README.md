# loop-wall-attribution fixtures

`partition-events/` is a hand-built event log with round numbers, so every term
of `span = provider + tool + loop` is checkable by hand rather than by rerunning
the code that produced it. Its timeline is chosen to exercise the two rules that
make the partition honest:

- A `tool_call` announcement sits at +200 ms, INSIDE the first provider wall. It
  must not open a tool-execution span; only `tool_call_update` at `in_progress`
  does. A reader who anchors tool time on the announcement gets a larger tool
  term and a smaller loop term from this same file.
- The second tool execution (+11300 to +13300 ms) OVERLAPS the second provider
  wall (+8300 to +12300 ms). Provider time wins the overlap, so tool time is
  1000 ms, not 2000 ms, and the three terms still sum to the span.

- Call `d` is announced at +6300 ms and reports `failed` at +7200 ms without
  ever reaching `in_progress` — a call rejected before dispatch. It is the case
  that separates the two anchorings: the announcement-anchored reading opens a
  900 ms tool span for a call that never ran, and takes those milliseconds out
  of the loop residual. Without it, a wrong anchoring is invisible here, because
  a call that does reach `in_progress` overwrites its own announcement.

It also carries one provider call with no `latency_ms` and one tool execution
that never closes, so the instrument's own blind-spot counters have a case.

`partition-llm/llm_transcript.jsonl` is the same trial's provider ledger. It
carries the two main calls the event log also logs, plus one verify-stage call
(+13400 to +14200 ms) that the event log's `llm_call_log` never records — the
shape that, on a real py-test run, hid 17 of 27 provider calls inside the loop
residual. With the transcript the residual gives those 800 ms back to the
provider; without it they read as loop time.

Expected from the event log alone: span 16300, provider 9000, tool 2000, loop
5300, dominant phase `tool_call_update` at 3100 ms. With the transcript:
provider 9800, loop 4500, `tool_call_update` at 2300 ms.
