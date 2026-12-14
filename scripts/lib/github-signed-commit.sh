#!/bin/bash
# Caller policy stays local; tree selection, modes, leases, signatures, and
# publication belong to the released connector's worktree adapter.
set -o pipefail
github_signed_commit_ensure_branch() {
  local repository="$1" branch="$2" base_sha="$3"
  local gh_bin="${BURIN_GH_BINARY:-gh}" ref_json remote_sha
  ref_json="$("$gh_bin" api "repos/${repository}/git/ref/heads/${branch}" 2>/dev/null || true)"
  if [ -z "$ref_json" ]; then ref_json='{}'; fi
  remote_sha="$(jq -r '.object.sha // empty' <<<"$ref_json")"
  printf '%s\n' "${remote_sha:-$base_sha}"
}

github_signed_commit_harn() {
  local owner_dir harn_bin name
  local -a grants=(--environment-policy granted)
  owner_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  harn_bin="${HARN_BIN:-${owner_dir}/../../Sources/BurinCore/Resources/bin/harn}"
  # Only names cross argv. Precedence and the private CLI read belong to Harn.
  for name in GH_TOKEN GITHUB_TOKEN GITHUB_INSTALLATION_TOKEN BURIN_PR_AGENT_WORKFLOW_TOKEN; do
    if [ -n "${!name:-}" ]; then
      grants+=(--grant "signed_${name}=env:${name},expose=${name},to=in_process")
    fi
  done
  "$harn_bin" run --no-sandbox "${grants[@]}" \
    "${owner_dir}/github-signed-commit.harn" "$@"
}

github_signed_commit_resolve_token() {
  github_signed_commit_harn -- --resolve-token
}

github_signed_commit_create() {
  local repository="$1" branch="$2" headline="$3" base_sha="$4"
  local project_root="$5" source="${6:-worktree}"
  jq -nc --arg owner "${repository%%/*}" --arg repo "${repository#*/}" \
    --arg branch "$branch" --arg headline "$headline" --arg base "$base_sha" \
    --arg dir "$project_root" --arg source "$source" \
    '{owner:$owner,repo:$repo,branch:$branch,headline:$headline,base_oid:$base,
      repo_dir:$dir,source:$source,create_branch:true,reset_branch:false}' \
    | github_signed_commit_harn
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ "${1:-}" == "--branch-head" ]]; then
    shift
    github_signed_commit_ensure_branch "$@"
  else
    github_signed_commit_create "$@"
  fi
fi
