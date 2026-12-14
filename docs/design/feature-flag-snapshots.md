# Feature flag snapshot contract

`burin-feature-flags` owns cache validation, freshness, local override
precedence, and enabled variants for IDE, TUI, and headless host snapshots.

## Native projection

The [Rust snapshot](../../crates/burin-tui/burin-feature-flags-rs/src/lib.rs)
accepts optional cache and overlay text plus an observation time. Missing or
invalid input supplies no values from that source. It performs no file,
environment, network, or clock reads.

The [UniFFI projection](../../crates/burin-tui/host-core-ffi/src/feature_flags.rs)
returns a snapshot with each flag's variant, source, and derived enabled state.
Its observation time is signed Unix milliseconds, including times before the epoch.
The [Swift reader](../../Sources/BurinCore/Services/FeatureFlags.swift) reads
files and resolves one snapshot per refresh. Its lookups, fallback values,
and observer notifications use memory without crossing the native interface.
The immutable read-policy projection supplies enabled variants for arbitrary
caller fallbacks and the cache policy embedded by Rust.

Typed cache and overlay dispositions preserve refusal diagnostics without
parsing again. Swift logs malformed, stale, and future-dated input and invalid
timestamps. Missing input doesn't produce warnings. An accepted empty map is
distinct from missing or refused input.

File adapters supply UTF-8 text. A read or UTF-8 decoding failure supplies no
text to the resolver, just like a missing file. `Missing` therefore means no
input was supplied; it doesn't prove the path is absent. These I/O failures
don't become malformed-JSON warnings. File adapters also mark local requests
invalid for read failures other than a missing file, so an unreadable overlay
cannot produce a successful empty arming receipt.

Swift observers receive changes to effective values. Replacing a cache timestamp
without changing a value doesn't notify them. Removing a local override reports
the remaining server value, or `off` with source `default` if no value remains.

Both daemons validate payload shape and RFC 3339 timestamp syntax through the
same Rust response decoder before atomically replacing their cache. A malformed
payload or timestamp preserves the previous file. Freshness is evaluated when
a reader captures its snapshot.

## Inputs and refusal

The cache is a JSON object with `evaluated_at` and `flags`. Optional `context`
defaults to an empty context. Flag values contain a string `variant` and one of
the typed sources. The evaluation date must be RFC 3339 to supply read values.

The [cache policy fixture](../../Sources/BurinCore/Resources/feature-flag-cache-policy.fixture.json)
owns the refresh interval, maximum cache age, and maximum future skew. Freshness
limits are inclusive. Stale, excessively future-dated, or malformed cache text
doesn't suppress a valid local overlay.

A local overlay maps names to booleans or string variants. Booleans resolve to
`on` or `off`. A malformed entry refuses the whole overlay, leaving the server
cache and caller fallback available. This replaces the IDE reader's earlier
behavior of retaining valid entries from an otherwise invalid overlay. Fix the
invalid entry to restore local overrides. Numeric `1` and `0` aren't booleans.

## Pipeline delivery

Canonical hosts inject one snapshot as `runtime.pipeline_input.feature_flag_variants`
and `feature_flag_requests: {variants, valid}`. The request map contains only local
overlay entries, independently of the effective value's source tag. A malformed
overlay sets `valid` to false; an absent overlay is a valid empty request map.

The Harn [consumer](../../Sources/BurinCore/Resources/pipelines/lib/host/feature-flags.harn)
freezes that snapshot for the run without reading machine-global files or parsing
the cache again. Session and experiment overrides still precede host values.
Custom hosts must deliver the same fields. Missing or malformed request metadata
produces a pending or failing arming receipt, never an empty successful witness.
