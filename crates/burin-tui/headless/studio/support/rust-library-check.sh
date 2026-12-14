#!/bin/sh
set -eu
studio_check_dir=$(mktemp -d "${TMPDIR:-/tmp}/studio-rust-check.XXXXXXXX")
trap 'rm -rf "$studio_check_dir"' EXIT HUP INT TERM
rustc --edition="${4:-2018}" --crate-name "$1" --crate-type rlib "$2" --out-dir "$studio_check_dir"
rustc --edition=2018 --test "$3" --extern "$1=$studio_check_dir/lib$1.rlib" -o "$studio_check_dir/check"
"$studio_check_dir/check"
