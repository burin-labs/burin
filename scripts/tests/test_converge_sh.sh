#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

mkdir -p \
  "$tmp_dir/scripts" \
  "$tmp_dir/crates/burin-tui/target/release" \
  "$tmp_dir/Sources/BurinCore/Resources/bin" \
  "$tmp_dir/Sources/BurinCore/Resources/pipelines/lib"

cp "$repo_root/scripts/converge.sh" "$tmp_dir/scripts/converge.sh"
chmod +x "$tmp_dir/scripts/converge.sh"

cat > "$tmp_dir/scripts/run-eval.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CONVERGE_RUN_EVAL_LOG"
printf 'eval-zig-feat-20260706-123456-abcd\n'
EOF
chmod +x "$tmp_dir/scripts/run-eval.sh"

cat > "$tmp_dir/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
printf 'harn v9.9.9\n'
EOF
chmod +x "$tmp_dir/Sources/BurinCore/Resources/bin/harn"

cat > "$tmp_dir/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CONVERGE_CARGO_LOG"
printf 'fake cargo build complete\n'
EOF
chmod +x "$tmp_dir/cargo"

printf 'FIREWORKS_API_KEY=fake-fireworks\n' > "$tmp_dir/.env"
printf 'v9.9.9\n' > "$tmp_dir/.harn-version"
printf 'pipeline loaded at runtime\n' > "$tmp_dir/Sources/BurinCore/Resources/pipelines/lib/runtime.harn"

run_eval_log="$tmp_dir/run-eval.log"
cargo_log="$tmp_dir/cargo.log"
export CONVERGE_RUN_EVAL_LOG="$run_eval_log"
export CONVERGE_CARGO_LOG="$cargo_log"

fake_bin="$tmp_dir/crates/burin-tui/target/release/burin"
printf '#!/usr/bin/env bash\n' > "$fake_bin"
chmod +x "$fake_bin"
touch -t 202001010000 "$fake_bin"
touch -t 202501010000 "$tmp_dir/Sources/BurinCore/Resources/pipelines/lib/runtime.harn"

PATH="$tmp_dir:$PATH" "$tmp_dir/scripts/converge.sh" zig-feat fw-gpt-oss-120b 1 \
  > "$tmp_dir/stdout-newer-pipeline" 2> "$tmp_dir/stderr-newer-pipeline"

if [[ -e "$cargo_log" ]]; then
  echo "newer runtime-loaded pipeline should not trigger a release cargo rebuild" >&2
  cat "$cargo_log" >&2
  exit 1
fi

if ! grep -q 'zig-feat --model fw-gpt-oss-120b --trials 1' "$run_eval_log"; then
  echo "converge.sh did not reach run-eval with the requested cell/model/trials" >&2
  cat "$run_eval_log" >&2
  exit 1
fi

rm "$fake_bin"
: > "$run_eval_log"

PATH="$tmp_dir:$PATH" "$tmp_dir/scripts/converge.sh" zig-feat fw-gpt-oss-120b 1 \
  > "$tmp_dir/stdout-missing-binary" 2> "$tmp_dir/stderr-missing-binary"

if ! grep -q -- 'build --locked -p burin-tui-app --bin burin --release' "$cargo_log"; then
  echo "missing release binary should still bootstrap cargo build" >&2
  cat "$cargo_log" >&2
  exit 1
fi

echo "PASS: scripts/tests/test_converge_sh.sh"
