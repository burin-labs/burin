// GENERATED FILE - DO NOT EDIT.
//
// Regenerate with:
//   scripts/generate-candidate-session-update-contract.ts [--revision <sha>]
// (without --revision it cuts at the commit the Harn pin resolves to)
//
// The `transcript_compacted` required/minimum/closed-object contract projected from Harn's canonical
// ACP session-update schema at the revision below. Its source path comes from
// Harn's generated protocol manifest; Harn generates its Rust validator from
// the same schema. This fixture compiles the candidate's exact schema rules as
// a consumer-side negative/positive contract check.
//
// WHAT THE DIGESTS DO AND DO NOT PROVE.
//
// `bodySha256` covers everything below this header. A test checks it on every
// pull request, so a hand edit of these checks reds offline. It says nothing
// about whether the body still matches the candidate.
//
// `sourceSha256` covers the ordered required/minimum/closed-object rules projected from
// the schema at `harnRevision`. Only a job holding a candidate Harn checkout
// can verify it; ordinary CI has no candidate to compare against. A candidate
// that changes its required set is caught by the repin rehearsal (bc#9073).
//
// `pinnedHarn` is the Harn pin the repository held when this was cut. The
// same offline test refuses the fixture once the pin names anything else, so
// a repin re-cuts it rather than leaving it to project a revision nobody is
// pinned to or rehearsing toward (bc#9090).
//
// harnRevision: a90460ebe2dbdfbacc9c23238f01ed9be9239528
// pinnedHarn: v0.10.204
// sourceSha256: 5dfbe27618024b9d8c6564cf9e89a049b1cbc8235e132ee57568a662e979dc1f
// bodySha256: 5c65e99ba5469d7bcb374ab9810a6809d892a52cd0221e9f65d494870495504b

fn candidate_transcript_compacted_contract(value: &Value) -> Result<(), serde_json::Error> {
    if value
        .pointer("")
        .and_then(Value::as_object)
        .is_some_and(|object| object.keys().any(|key| !["_meta","sessionUpdate"].contains(&key.as_str())))
    {
        return Err(serde::de::Error::custom("session update root has an additional property"));
    }
    if value.pointer("/_meta").is_none() {
        return Err(serde::de::Error::custom("session update _meta is required"));
    }
    if value.pointer("/_meta/harn").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn is required"));
    }
    if value.pointer("/_meta/harn/archivedMessages").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.archivedMessages is required"));
    }
    if value.pointer("/_meta/harn/archivedMessages").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.archivedMessages is below its minimum"));
    }
    if value.pointer("/_meta/harn/compactionPolicy").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.compactionPolicy is required"));
    }
    if value.pointer("/_meta/harn/engineStrategy").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.engineStrategy is required"));
    }
    if value.pointer("/_meta/harn/estimatedTokensAfter").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.estimatedTokensAfter is required"));
    }
    if value.pointer("/_meta/harn/estimatedTokensAfter").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.estimatedTokensAfter is below its minimum"));
    }
    if value.pointer("/_meta/harn/estimatedTokensBefore").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.estimatedTokensBefore is required"));
    }
    if value.pointer("/_meta/harn/estimatedTokensBefore").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.estimatedTokensBefore is below its minimum"));
    }
    if value.pointer("/_meta/harn/hardLimitTokens").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.hardLimitTokens is required"));
    }
    if value.pointer("/_meta/harn/hardLimitTokens").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.hardLimitTokens is below its minimum"));
    }
    if value.pointer("/_meta/harn/instructionMode").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.instructionMode is required"));
    }
    if value.pointer("/_meta/harn/instructionSource").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.instructionSource is required"));
    }
    if value.pointer("/_meta/harn/mode").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.mode is required"));
    }
    if value.pointer("/_meta/harn/reason").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.reason is required"));
    }
    if value.pointer("/_meta/harn/recap").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.recap is required"));
    }
    if value.pointer("/_meta/harn/receiptId").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.receiptId is required"));
    }
    if value.pointer("/_meta/harn/requestedStrategy").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.requestedStrategy is required"));
    }
    if value.pointer("/_meta/harn/resolvedThresholdTokens").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.resolvedThresholdTokens is required"));
    }
    if value.pointer("/_meta/harn/resolvedThresholdTokens").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.resolvedThresholdTokens is below its minimum"));
    }
    if value.pointer("/_meta/harn/schemaVersion").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.schemaVersion is required"));
    }
    if value.pointer("/_meta/harn/schemaVersion").and_then(Value::as_i64).is_some_and(|number| number < 0) {
        return Err(serde::de::Error::custom("session update _meta.harn.schemaVersion is below its minimum"));
    }
    if value.pointer("/_meta/harn/snapshotAssetId").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.snapshotAssetId is required"));
    }
    if value.pointer("/_meta/harn/sourceMeasurement").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.sourceMeasurement is required"));
    }
    if value.pointer("/_meta/harn/strategy").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.strategy is required"));
    }
    if value.pointer("/_meta/harn/thresholdSource").is_none() {
        return Err(serde::de::Error::custom("session update _meta.harn.thresholdSource is required"));
    }
    if value.pointer("/sessionUpdate").is_none() {
        return Err(serde::de::Error::custom("session update sessionUpdate is required"));
    }
    Ok(())
}
