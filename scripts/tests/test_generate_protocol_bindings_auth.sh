#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/burin-protocol-bindings-auth.XXXXXX")"
TMP_ROOT="$(cd "$TMP_ROOT" && pwd -P)"
trap 'rm -rf "$TMP_ROOT"' EXIT

FAKE_BIN="$TMP_ROOT/bin"
FIXTURE_ROOT="$TMP_ROOT/checkout"
CURL_LOG="$TMP_ROOT/curl-urls.log"
CURL_CONFIG_LOG="$TMP_ROOT/curl-config.log"
mkdir -p "$FAKE_BIN"
mkdir -p "$FIXTURE_ROOT/scripts" "$FIXTURE_ROOT/Sources/BurinCore/ACP" "$FIXTURE_ROOT/Sources/BurinCore/Harn" \
  "$FIXTURE_ROOT/crates/burin-tui/protocol/src" "$FIXTURE_ROOT/burin-portal/src/generated"
cp "$ROOT_DIR/scripts/generate-protocol-bindings.ts" "$FIXTURE_ROOT/scripts/"
cp -R "$ROOT_DIR/scripts/lib" "$FIXTURE_ROOT/scripts/"
cp "$ROOT_DIR/.harn-version" "$FIXTURE_ROOT/"
if [[ -f "$ROOT_DIR/.harn-revision" ]]; then cp "$ROOT_DIR/.harn-revision" "$FIXTURE_ROOT/"; fi
cp "$ROOT_DIR/Sources/BurinCore/ACP/HarnProtocol.generated.swift" "$FIXTURE_ROOT/Sources/BurinCore/ACP/"
cp "$ROOT_DIR/Sources/BurinCore/Harn/HarnRunSessionView.generated.swift" "$FIXTURE_ROOT/Sources/BurinCore/Harn/"
cp "$ROOT_DIR/crates/burin-tui/protocol/src/harn_protocol_generated.rs" "$FIXTURE_ROOT/crates/burin-tui/protocol/src/"
cp -R "$ROOT_DIR/crates/burin-tui/protocol/src/harn_protocol_generated" "$FIXTURE_ROOT/crates/burin-tui/protocol/src/"
cp "$ROOT_DIR/burin-portal/src/generated/harn-protocol.ts" "$FIXTURE_ROOT/burin-portal/src/generated/"
: > "$CURL_LOG"
: > "$CURL_CONFIG_LOG"

cat > "$FAKE_BIN/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
set -euo pipefail

: "${BURIN_TEST_REPO_ROOT:?}"
: "${BURIN_TEST_CURL_LOG:?}"
: "${BURIN_TEST_CURL_CONFIG_LOG:?}"

url=""
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --config)
      cat "$2" >> "$BURIN_TEST_CURL_CONFIG_LOG"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

printf '%s\n' "$url" >> "$BURIN_TEST_CURL_LOG"
case "$url" in
  *api.github.com*/HarnProtocol.swift\?*)
    cat "$BURIN_TEST_REPO_ROOT/Sources/BurinCore/ACP/HarnProtocol.generated.swift"
    ;;
  *api.github.com*/HarnRunSessionView.swift\?*)
    cat "$BURIN_TEST_REPO_ROOT/Sources/BurinCore/Harn/HarnRunSessionView.generated.swift"
    ;;
  *api.github.com*/harn-protocol.ts\?*)
    cat "$BURIN_TEST_REPO_ROOT/burin-portal/src/generated/harn-protocol.ts"
    ;;
  *api.github.com*/harn-protocol.rs\?*)
    rust_facade="$BURIN_TEST_REPO_ROOT/crates/burin-tui/protocol/src/harn_protocol_generated.rs"
    sed '/^include!(/,$d' "$rust_facade"
    while IFS= read -r include_path; do
      cat "$BURIN_TEST_REPO_ROOT/crates/burin-tui/protocol/src/$include_path"
    done < <(sed -n 's/^include!("\([^"]*\)");$/\1/p' "$rust_facade")
    ;;
  *)
    printf 'unexpected curl URL: %s\n' "$url" >&2
    exit 42
    ;;
esac
FAKE_CURL
chmod +x "$FAKE_BIN/curl"

run_generator() {
  env \
  -u GH_TOKEN \
  GITHUB_TOKEN="protocol-bindings-test-token" \
  BURIN_TEST_REPO_ROOT="$ROOT_DIR" \
  BURIN_TEST_CURL_LOG="$CURL_LOG" \
  BURIN_TEST_CURL_CONFIG_LOG="$CURL_CONFIG_LOG" \
  PATH="$FAKE_BIN:$PATH" \
  node --experimental-strip-types --no-warnings \
    "$FIXTURE_ROOT/scripts/generate-protocol-bindings.ts" "$@"
}

run_generator --check

if grep -Fq "raw.githubusercontent.com" "$CURL_LOG"; then
  echo "expected authenticated GitHub API downloads, got raw.githubusercontent.com" >&2
  cat "$CURL_LOG" >&2
  exit 1
fi

grep -Fq "api.github.com/repos/burin-labs/harn/contents/spec/protocol-artifacts/HarnProtocol.swift" "$CURL_LOG"
grep -Fq "api.github.com/repos/burin-labs/harn/contents/spec/protocol-artifacts/HarnRunSessionView.swift" "$CURL_LOG"
grep -Fq "api.github.com/repos/burin-labs/harn/contents/spec/protocol-artifacts/harn-protocol.ts" "$CURL_LOG"
grep -Fq "api.github.com/repos/burin-labs/harn/contents/spec/protocol-artifacts/harn-protocol.rs" "$CURL_LOG"
grep -Fq "Authorization: Bearer protocol-bindings-test-token" "$CURL_CONFIG_LOG"
grep -Fq "Accept: application/vnd.github.raw" "$CURL_CONFIG_LOG"

if grep -Fq "protocol-bindings-test-token" "$CURL_LOG"; then
  echo "token leaked into curl URL/argv log" >&2
  cat "$CURL_LOG" >&2
  exit 1
fi

# Candidate codegen must install temporary cases before the next writer builds
# the Rust protocol. Remove one real case from each consumer and exercise the
# actual binding writer with the candidate revision, not a stubbed writer.
mkdir -p "$FIXTURE_ROOT/scripts/config" "$FIXTURE_ROOT/Sources/BurinCore/Harn" \
  "$FIXTURE_ROOT/Sources/BurinCore/Transcript"
cp "$ROOT_DIR/scripts/config/gate-read-scope.json" "$FIXTURE_ROOT/scripts/config/"
cp "$ROOT_DIR/Sources/BurinCore/ACP/HarnSessionUpdatePayload.swift" "$FIXTURE_ROOT/Sources/BurinCore/ACP/"
cp "$ROOT_DIR/Sources/BurinCore/Harn/HarnHostServer+SessionUpdate.swift" "$FIXTURE_ROOT/Sources/BurinCore/Harn/"
cp "$ROOT_DIR/Sources/BurinCore/Transcript/TranscriptACPRouter.swift" "$FIXTURE_ROOT/Sources/BurinCore/Transcript/"
cp "$ROOT_DIR/crates/burin-tui/protocol/src/session_update_payload.rs" "$FIXTURE_ROOT/crates/burin-tui/protocol/src/"
perl -0pi -e 's/^    "state_update",\n//m; s/^        ACPTypedSessionUpdate::State\(_\) => "state_update",\n//m' \
  "$FIXTURE_ROOT/crates/burin-tui/protocol/src/session_update_payload.rs"
perl -0pi -e 's/^        case \.state_update: return "state_update"\n//m' \
  "$FIXTURE_ROOT/Sources/BurinCore/ACP/HarnSessionUpdatePayload.swift"
perl -0pi -e 's/^        case \.state_update:\n            \/\/ The VM bridge owns turn state; the update has no transcript entry.\n            return true\n//m' \
  "$FIXTURE_ROOT/Sources/BurinCore/Harn/HarnHostServer+SessionUpdate.swift"
perl -0pi -e 's/\.state_update, //' "$FIXTURE_ROOT/Sources/BurinCore/Transcript/TranscriptACPRouter.swift"
candidate_revision=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if [[ -f "$FIXTURE_ROOT/.harn-revision" ]]; then
  mv "$FIXTURE_ROOT/.harn-revision" "$TMP_ROOT/original-harn-revision"
fi
printf '%s\n' "$candidate_revision" > "$FIXTURE_ROOT/.harn-revision"
BURIN_REPIN_CANDIDATE_REVISION="$candidate_revision" run_generator --check > "$TMP_ROOT/candidate-check.log" 2>&1
[[ ! -e "$FIXTURE_ROOT/.harn/candidate-session-update-repair.json" ]]
BURIN_REPIN_CANDIDATE_REVISION="$candidate_revision" run_generator > "$TMP_ROOT/candidate-write.log" 2>&1
grep -Fq 'candidate session updates need real consumer repair for: state_update' "$TMP_ROOT/candidate-write.log"
node -e 'const r = require(process.argv[1]); if (r.revision !== process.argv[2] || r.kinds.join() !== "state_update" || r.files.length !== 4 || r.observedKinds.length === 0) process.exit(1)' \
  "$FIXTURE_ROOT/.harn/candidate-session-update-repair.json" "$candidate_revision"

# Return to the release pin for the malformed-fetch controls below.
rm "$FIXTURE_ROOT/.harn-revision"
if [[ -f "$TMP_ROOT/original-harn-revision" ]]; then
  mv "$TMP_ROOT/original-harn-revision" "$FIXTURE_ROOT/.harn-revision"
fi

while IFS= read -r generated_rust_file; do
  line_count="$(wc -l < "$generated_rust_file")"
  if [[ "$line_count" -gt 1500 ]]; then
    echo "generated Rust projection exceeds the 1,500-line cap: $generated_rust_file ($line_count)" >&2
    exit 1
  fi
done < <(find \
  "$ROOT_DIR/crates/burin-tui/protocol/src/harn_protocol_generated.rs" \
  "$ROOT_DIR/crates/burin-tui/protocol/src/harn_protocol_generated" \
  -type f -name '*.rs' -print)

# The private checkout owns its cache, so a warm developer cache cannot skip
# the authenticated fetch or hide a malformed downloaded projection.
if [[ -f "$FIXTURE_ROOT/.harn-revision" ]]; then
  pinned_harn_ref="$(<"$FIXTURE_ROOT/.harn-revision")"
else
  pinned_harn_ref="$(<"$FIXTURE_ROOT/.harn-version")"
fi
cached_swift="$FIXTURE_ROOT/.harn-tmp/harn-source-cache/$pinned_harn_ref/spec/protocol-artifacts/HarnProtocol.swift"
[[ -f "$cached_swift" ]]
sed '/^public enum HarnACPDispatchedMethod:/,/^}/d' \
  "$ROOT_DIR/Sources/BurinCore/ACP/HarnProtocol.generated.swift" > "$cached_swift"

if run_generator --prefetch > "$TMP_ROOT/prefetch.log" 2>&1; then
  echo 'FAIL: prefetch accepted a missing Swift method family' >&2
  exit 1
fi
grep -Fq 'DISPATCHED: Swift 0, Rust ' "$TMP_ROOT/prefetch.log"
if run_generator > "$TMP_ROOT/write.log" 2>&1; then
  echo 'FAIL: generation accepted a missing Swift method family' >&2
  exit 1
fi
grep -Fq 'DISPATCHED: Swift 0, Rust ' "$TMP_ROOT/write.log"
cmp "$ROOT_DIR/Sources/BurinCore/ACP/HarnProtocol.generated.swift" \
  "$FIXTURE_ROOT/Sources/BurinCore/ACP/HarnProtocol.generated.swift"
cmp "$ROOT_DIR/crates/burin-tui/protocol/src/harn_protocol_generated.rs" \
  "$FIXTURE_ROOT/crates/burin-tui/protocol/src/harn_protocol_generated.rs"
cmp "$ROOT_DIR/burin-portal/src/generated/harn-protocol.ts" "$FIXTURE_ROOT/burin-portal/src/generated/harn-protocol.ts"
echo 'PASS: authenticated projection fetch and method parity refuse a missing family before writes'
