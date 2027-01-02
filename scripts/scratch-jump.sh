# scratch-jump.sh <bundle> <out> <way> <rounds>: repeats the look at the end of the chat, three at a time.
main() {
bundle=$1; out=$2; way=$3; rounds=$4
cd "$(dirname "$bundle")" || exit 1
mkdir -p "$out"; : > "$out/result"
xctest=$(xcrun --find xctest)
test=testWhatIsDrawnAtTheEnd; [ "$way" = shrink ] && test=testWhatIsDrawnWhenTheHeightChanges
only=BurinAppTests.ConversationStreamingTests/$test
[ "$way" = cost ] && only=BurinAppTests.ConversationStreamingTests/testWhatBothWaysCost
[ "$way" = busy ] && only=BurinAppTests.ConversationStreamingTests/testJumpsWhileBusy
[ "$way" = triggers ] && only=BurinAppTests.ConversationStreamingTests/testJumpTriggers
[ "$way" = far ] && only=BurinAppTests.ConversationStreamingTests/testAFarJumpStaysOnItsMessageUntilTheReaderMoves
[ "$way" = tests ] && only=BurinAppTests.ConversationStreamingTests/testFinishedParagraphsAndCodeAreNotProcessedAgain,BurinAppTests.ConversationStreamingTests/testStreamedTextRedrawsOnlyItsOwnRow,BurinAppTests.ConversationStreamingTests/testTypingRedrawsTheComposerOnly,BurinAppTests.ConversationStreamingTests/testStreamedReplyDrawsTheSameAsTheWholeReply,BurinAppTests.ConversationStreamingTests/testAGrowingReplyStaysInViewForAReaderAtTheEnd,BurinAppTests.ConversationStreamingTests/testAChatOpensAtItsEndWhileTheMainQueueIsHeldUp,BurinAppTests.ConversationStreamingTests/testAReaderWhoScrolledUpIsNeverMoved,BurinAppTests.ConversationStreamingTests/testScrollingBackToTheEndOrSendingAMessageFollowsAgain,BurinAppTests.ConversationStreamingTests/testAFarJumpStaysOnItsMessageUntilTheReaderMoves,BurinAppTests.AssistantPaneLayoutTests,BurinAppTests.TranscriptViewDensityTests,BurinAppTests.TranscriptViewSnapshotTests
sw_vers >> "$out/result"
run() { # <log>
  mkdir -p "$1-home"
  /usr/bin/env BURIN_JUMP="$way" BURIN_JUMP_LOG="$1" BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_HOME="$1-home" DYLD_LIBRARY_PATH="$LIBRARY" \
    DYLD_FRAMEWORK_PATH="$PWD" perl -e 'alarm shift; exec @ARGV' 900 "$xctest" -XCTest "$only" "$bundle" > "$1" 2>&1
  rm -rf "$1-home"
}
for round in $(seq 1 "$rounds"); do
  for copy in 1 2 3; do run "$out/$way-$round-$copy.log" & done
  wait
  [ "$round" -gt 1 ] && rm -f "$out/$way-$round"-*-ok-*.png
done
echo "$way: runs $(ls "$out"/*.log | wc -l), finished $(cat "$out"/*.log | grep -ac "\]' passed (")" >> "$out/result"
cat "$out"/*.log | grep -a "^SEE" | sed 's/: [-0-9]*-[-0-9]* at.*//' | sort | uniq -c >> "$out/result"
grep -a "^SEE" "$out/$way-1-1.log" >> "$out/result"
cat "$out"/*.log | grep -a "' passed (\|' failed (\|' skipped\|error: -" | sed 's/.*Tests\.//; s/ ([0-9.]* seconds)//' | sort | uniq -c | sort -rn | head -60 >> "$out/result"
cat "$out/result"
}
main "$@"; exit
