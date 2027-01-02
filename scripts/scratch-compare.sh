# scratch-compare.sh <folder of the new list's products> <folder of main's products> <out>: times a growing reply in both, by turns,
# then records where the time goes. LIBRARY names the host library's folder.
main() {
new=$1; old=$2; out=$3
mkdir -p "$out"; : > "$out/result"
xctest=$(xcrun --find xctest)
run() { # <products> <log>
  cd "$1" || exit 1
  bundle=$(find . -maxdepth 1 -name '*.xctest' | grep -E '/(BurinAppTests|[A-Za-z]*PackageTests)\.xctest$' | head -1)
  mkdir -p "$2-home"
  exec /usr/bin/env BURIN_RUN_PERF_TESTS=1 BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_HOME="$2-home" DYLD_LIBRARY_PATH="$LIBRARY" \
    DYLD_FRAMEWORK_PATH="$PWD" perl -e 'alarm shift; exec @ARGV' 900 "$xctest" -XCTest BurinAppTests.ConversationStreamingPerfTests "$bundle" > "$2" 2>&1
}
for n in 1 2 3 4; do
  (run "$new" "$out/new-$n.log"); (run "$old" "$out/old-$n.log")
done
for name in new old; do
  (run "${!name}" "$out/sampled-$name.log") & pid=$!
  # The chat of 300 messages, once its reply has begun.
  for _ in $(seq 600); do grep -q "PERF idle messages=20" "$out/sampled-$name.log" 2>/dev/null && break; sleep 0.5; done
  sleep 6
  sample "$pid" 30 1 -mayDie -file "$out/sample-$name.txt" > /dev/null 2>&1
  wait "$pid"
done
rm -rf "$out"/*-home
for name in new old; do for what in "flush messages=20 " "flush messages=300 " "flush messages=1000 " "idle messages=300 " "finish messages=300 " "letter messages=300 "; do
  grep -ah "PERF $what" "$out/$name"-*.log | sed "s/^/$name /; s/ | .*//" >> "$out/result"
done; done
cat "$out/result"
}
main "$@"; exit
