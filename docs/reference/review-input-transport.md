# Headless review input transport

The headless host projects these fields under `review` in the pipeline input.
The same boundary serves a fetched pull request and a materialized local diff.

| Field | Meaning |
| --- | --- |
| `diff` | Raw patch bytes supplied to the bounded prompt. |
| `full_diff` | Complete patch, including omitted hunks and deleted lines; `null` when no source was supplied. |
| `diff_completeness.status` | `complete` for equal source and served text, `truncated` for a strict served prefix, or `unavailable` for absent or inconsistent input. |
| `diff_completeness.whole_bytes` | UTF-8 byte count of the supplied complete patch; `null` for absent input. |
| `diff_completeness.served_bytes` | UTF-8 byte count of the supplied prompt patch; `null` for absent input. |
| `diff_completeness.reason` | Explanation of truncation or unavailable input; empty for complete input. |

A supplied empty patch is measured: `complete`, zero bytes, and `full_diff` of
`""`. Missing source or a failed diff fetch has unknown counts. An inconsistent projection retains
its measured counts and complete source but reports `unavailable`.

The host compares the actual strings. A metadata flag or human-readable
warning cannot replace that measurement. The GitHub producer places its
truncation warning in task prose and keeps the served patch an exact source
prefix.

This record describes transport completeness. It does not establish that a
model reviewed the supplied source. Review completion and change attribution
belong to the Harn receipt owner; their consumer integration is tracked in
issue #10240.
