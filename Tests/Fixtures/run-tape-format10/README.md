# Format 10 recording

`run.tape` is an actual recording of `record.harn`, with a paused clock and
mocked model responses. Its two calls exercise an inline response and an
11,094-byte CAS response. Both responses contain the producer's stable token
placeholder. The original synthetic token is absent from the tape and sidecar.

The recording used the retained Linux CLI with SHA-256
`d8df2418b8312d5f859ac74b6ea57aed0182749699ec6b547e39236629fdbbf7`.
That binary reports an older build stamp, `5a97a3a`; it is a development artifact,
not a released CLI. Its observed header is format 10. The reviewed format owner
is Harn commit `b7830c69036642579dd2831c58307eb214152e1d`, also present unchanged
in consumer candidate `50d7fc9fcd9c3871a6e96efd91e384e8519a3cda`.

Regenerate using a CLI containing the format 10 privacy recorder:

```sh
harn test-bench run record.harn --start-at 1767225600000 --emit-tape run.tape
```

`RunTapeFormat10Tests` exercises the actual event reader and timeline. Mutated
copies cover other eligibility values, malformed calls and a future version;
they do not claim to be recordings of those producer paths. Harn owns whether
an inspected recording can be used for branch replay.
