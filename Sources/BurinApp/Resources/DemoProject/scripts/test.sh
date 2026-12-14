#!/usr/bin/env sh
set -eu

cd "$(dirname "$0")/.."
exec /usr/bin/osascript -l JavaScript Tests/parser.test.js
