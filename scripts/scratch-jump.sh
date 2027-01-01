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
for round in $(seq 1 25); do
  for way in main new; do
    for turn in 1 2 3 4; do
      for copy in 1 2 3; do
        run "$out/$way-$round-$turn-$copy.log" $way $T/testJumpsReachMessagesFarOffScreen &
      done
      wait
    done
  done
done
for way in main new; do
  echo "$way: passed $(grep -la "FarOffScreen\]' passed" "$out/$way"-*.log | wc -l), failed $(grep -la "FarOffScreen\]' failed" "$out/$way"-*.log | wc -l), of 300" >> "$out/result"
  grep -ah "FarOffScreen\]' " "$out/$way"-*.log | grep -oE "\([0-9.]+ seconds" | tr -d '(' | sort -n | awk '{a[NR]=$1} END {print "  seconds: middle " a[int((NR+1)/2)] ", longest " a[NR]}' >> "$out/result"
  grep -ah "error: -" "$out/$way"-*.log | sed -E 's/^.*FarOffScreen\] : //' | cut -c1-160 | sort | uniq -c | sort -rn | head -12 >> "$out/result"
done
# Keep every failure and a few passes to compare with.
grep -La "FarOffScreen\]' passed" "$out"/main-*.log "$out"/new-*.log | tr '\n' ' ' >> "$out/result"
grep -la "FarOffScreen\]' passed" "$out"/main-*.log "$out"/new-*.log | grep -v -- "-1-1-" | xargs rm -f
echo >> "$out/result"
run "$out/class.log" new $T
grep -a "error: -\|' failed\|Executed" "$out/class.log" | cut -c1-300 | tail -12 >> "$out/result"
cat "$out/result"
}
main "$@"; exit
