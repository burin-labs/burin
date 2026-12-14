#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

remote="$tmp_dir/origin.git"
work="$tmp_dir/work"
capture="$tmp_dir/install.env"
install_bin="$tmp_dir/install bin"

git init --bare "$remote" >/dev/null
git init -b main "$work" >/dev/null
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Burin Test"
git -C "$work" config commit.gpgsign false
git -C "$work" config tag.gpgsign false
mkdir -p "$work/scripts"
cp "$repo_root/scripts/update-global-burin.sh" "$work/scripts/update-global-burin.sh"
chmod +x "$work/scripts/update-global-burin.sh"
cat > "$work/scripts/install-tui.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

{
  printf 'cwd=%s\n' "$(pwd)"
  printf 'target=%s\n' "${CARGO_TARGET_DIR:-}"
  printf 'bin=%s\n' "${BURIN_INSTALL_BIN_DIR:-}"
} > "${UPDATE_TEST_CAPTURE:?}"
printf 'fake install-tui ran\n'
EOF
chmod +x "$work/scripts/install-tui.sh"
git -C "$work" add scripts
git -C "$work" commit -m initial >/dev/null
git -C "$work" remote add origin "$remote"
git -C "$work" push -u origin main >/dev/null 2>&1

"$work/scripts/update-global-burin.sh" --help > "$tmp_dir/help.out"
grep -q "Usage: burin update" "$tmp_dir/help.out"
grep -q "BURIN_INSTALL_BIN_DIR" "$tmp_dir/help.out"
grep -q "BURIN_INSTALL_ARTIFACT_DIR" "$tmp_dir/help.out"
grep -q "target/local-install" "$tmp_dir/help.out"

UPDATE_TEST_CAPTURE="$capture" \
  BURIN_INSTALL_BIN_DIR="$install_bin" \
  "$work/scripts/update-global-burin.sh" > "$tmp_dir/update.out"

grep -q "fake install-tui ran" "$tmp_dir/update.out"
grep -q "cwd=$work" "$capture"
grep -q "target=target/local-install" "$capture"
grep -q "bin=$install_bin" "$capture"

UPDATE_TEST_CAPTURE="$capture" \
  CARGO_TARGET_DIR="$tmp_dir/custom target" \
  "$work/scripts/update-global-burin.sh" > "$tmp_dir/update-custom.out"

grep -q "target=$tmp_dir/custom target" "$capture"

echo "update-global-burin tests passed"
