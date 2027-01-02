# scratch-list.sh <bundle> <out>: each class once, then the repeats. LIBRARY names the host library's folder.
main() {
bundle=$1; out=$2
cd "$(dirname "$bundle")" || exit 1
mkdir -p "$out"; : > "$out/result"
xctest=$(xcrun --find xctest)
run() { # <log> <tests>
  mkdir -p "$1-home"
  /usr/bin/env BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_HOME="$1-home" DYLD_LIBRARY_PATH="$LIBRARY" \
    DYLD_FRAMEWORK_PATH="$PWD" perl -e 'alarm shift; exec @ARGV' 600 "$xctest" -XCTest "$2" "$bundle" > "$1" 2>&1
  rm -rf "$1-home"
}
T=BurinAppTests
[ -n "${ONLY:-}" ] && { run "$out/only.log" "$ONLY"; grep -a "^TAB\|^NUMBER\|Executed" "$out/only.log"; exit; }
for c in TranscriptListTests TranscriptListUseTests ConversationStreamingTests TranscriptViewSnapshotTests CrossSurfaceAcceptanceAppTests \
  AssistantPaneLayoutTests AssistantAccessTests ChatTabPageTests AgentModeComposerSteeringTests ConversationStreamingPerfTests; do
  run "$out/$c.log" $T.$c
  grep -aoE "Test Case '-.*' (passed|failed) .*" "$out/$c.log" | sed "s/^Test Case '-.BurinAppTests.//" >> "$out/result"
  echo "$c $(grep -a 'Executed .* tests' "$out/$c.log" | tail -1)" >> "$out/result"
done
all=$T.ConversationStreamingTests/testJumpsReachMessagesFarOffScreen,$T.TranscriptListTests,$T.TranscriptListUseTests
n=0
while [ $n -lt 15 ]; do
  for copy in 1 2 3; do n=$((n + 1)); run "$out/repeat-$n.log" "$all" & done
  wait
done
grep -ahoE "Test Case '-.*' (passed|failed|skipped)" "$out"/repeat-*.log | sort | uniq -c >> "$out/result"
echo "finished repeats: $(grep -la 'Executed .* tests' "$out"/repeat-*.log | wc -l) of 15" >> "$out/result"
grep -ah "^NUMBER\|error: -" "$out"/*.log | cut -c1-400 | sort | uniq -c | head -60 >> "$out/result"
cat "$out/result"
}
main "$@"; exit
