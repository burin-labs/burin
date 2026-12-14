#!/bin/bash
# Process adapter fixture. The real connector behavior is exercised separately
# by test_github_signed_commit_harn.harn, including signature and mode refusals.
set -euo pipefail
request="$(cat)"
if [ -n "${FAKE_GH_LOG:-}" ]; then echo signed-publish >> "$FAKE_GH_LOG"; fi
if [ -n "${BURIN_PR_AGENT_GH_LOG:-}" ]; then echo signed-publish >> "$BURIN_PR_AGENT_GH_LOG"; fi
if [ -n "${BURIN_PR_AGENT_GRAPHQL_INPUT_COPY:-}" ]; then
  printf '%s\n' "$request" > "$BURIN_PR_AGENT_GRAPHQL_INPUT_COPY"
fi
if [ -n "${MOCK_REQUEST_PATH:-}" ]; then printf '%s\n' "$request" > "$MOCK_REQUEST_PATH"; fi
if [ "${FAKE_GH_COMMIT_ERRORS:-0}" = 1 ] || [ -n "${MOCK_ERRORS:-}" ]; then
  echo 'signed commit failed: signature_invalid' >&2
  exit 1
fi
printf '%s\n' "${MOCK_COMMIT_OID:-1111111111111111111111111111111111111111}"
