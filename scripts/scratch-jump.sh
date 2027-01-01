# scratch-jump.sh <bundle> <out>: repeats the far jump test the old way and the new way. LIBRARY names the host library's folder.
main() {
bundle=$1; out=$2
cd "$(dirname "$bundle")" || exit 1
mkdir -p "$out"; : > "$out/result"
xctest=$(xcrun --find xctest)
sw_vers >> "$out/result"
T=BurinAppTests.ConversationStreamingTests
run() { # <log> <way> <tests>
  mkdir -p "$1-home"
  /usr/bin/env BURIN_JUMP="$2" BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_HOME="$1-home" DYLD_LIBRARY_PATH="$LIBRARY" \
    DYLD_FRAMEWORK_PATH="$PWD" perl -e 'alarm shift; exec @ARGV' 240 "$xctest" -XCTest "$3" "$bundle" > "$1" 2>&1
  rm -rf "$1-home"
}
for round in $(seq 1 100); do
  for copy in 1 2 3; do run "$out/far-$round-$copy.log" new $T/testJumpsReachMessagesFarOffScreen & done
  wait
done
NEW=$T/testAJumpHoldsWhenTheListMovesItselfLater,$T/testAJumpDoesNotPullTheReaderBack,$T/testScrollingEndsAJump
for round in $(seq 1 10); do
  for copy in 1 2 3; do run "$out/hold-$round-$copy.log" new $NEW & done
  wait
done
for kind in far hold; do
  echo "$kind: runs $(ls "$out/$kind"-*.log | wc -l), tests passed $(cat "$out/$kind"-*.log | grep -ac "\]' passed ("), failed $(cat "$out/$kind"-*.log | grep -ac "\]' failed (")" >> "$out/result"
  grep -ah "error: -" "$out/$kind"-*.log | cut -c1-300 | sort | uniq -c | sort -rn | head -12 >> "$out/result"
done
grep -La "with 0 failures" "$out"/far-*.log "$out"/hold-*.log | tr '\n' ' ' >> "$out/result"
echo >> "$out/result"
run "$out/class.log" new $T
grep -a "error: -\|' failed\|' passed (\|Executed" "$out/class.log" | cut -c1-300 >> "$out/result"
cat "$out/result"
}
main "$@"; exit
