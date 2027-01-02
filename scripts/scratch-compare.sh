# scratch-compare.sh <folder of the new list's products> <folder of main's products> <out>: a growing reply in both, by turns,
# then where the time goes. LIBRARY names the host library's folder.
main() {
new=$1; old=$2; out=$3
mkdir -p "$out"; : > "$out/result"
xctest=$(xcrun --find xctest)
run() { # <products> <log> <setting>...
  cd "$1" || exit 1
  log=$2; shift 2
  bundle=$(find . -maxdepth 1 -name '*.xctest' | grep -E '/(BurinAppTests|[A-Za-z]*PackageTests)\.xctest$' | head -1)
  mkdir -p "$log-home"
  exec /usr/bin/env "$@" BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_HOME="$log-home" DYLD_LIBRARY_PATH="$LIBRARY" \
    DYLD_FRAMEWORK_PATH="$PWD" perl -e 'alarm shift; exec @ARGV' 900 "$xctest" -XCTest BurinAppTests.ReplyProfile "$bundle" > "$log" 2>&1
}
for n in 1 2 3 4 5; do
  (run "$new" "$out/new-$n.log" X=1); (run "$old" "$out/old-$n.log" X=1)
done
for name in new old; do
  (run "${!name}" "$out/sampled-$name.log" PROFILE=1) & pid=$!
  for _ in $(seq 600); do grep -q "^RECORD" "$out/sampled-$name.log" 2>/dev/null && break; sleep 0.5; done
  sleep 3
  sample "$pid" 12 1 -file "$out/sample-$name.txt" > "$out/sample-$name.log" 2>&1
  kill "$pid" 2>/dev/null
  wait "$pid"
  echo "recorded $name: $(wc -l < "$out/sample-$name.txt") lines" >> "$out/result"
done
rm -rf "$out"/*-home
for name in new old; do for m in 20 300 1000; do
  grep -ah "^REPLY messages=$m " "$out/$name"-[0-9].log | python3 -I -c '
import re, statistics as s, sys
rows = [dict(re.findall(r"(\w+)=(\S+)", l)) for l in sys.stdin]
m = lambda k: round(s.median(float(r[k]) for r in rows), 2)
print(sys.argv[1], sys.argv[2], "replies", len(rows), "flush", m("flush"), "p95", m("p95"), "max", m("max"), "finish", m("finish"),
      "onscreen", sum(r["reply"] == "onscreen" for r in rows), "parsed", sorted({r["parsed"] for r in rows})[:4]) if rows else print(sys.argv[1], sys.argv[2], "NOTHING")
' "$name" "$m" >> "$out/result"
done; done
grep -ah "error:\|Executed" "$out"/*.log | cut -c1-300 | sort | uniq -c >> "$out/result"
cat "$out/result"
}
main "$@"; exit
