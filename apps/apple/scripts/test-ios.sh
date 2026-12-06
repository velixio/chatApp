#!/bin/bash
# Generates the Xcode project and runs the iPhone UI tests on an available simulator.
# IOS_RUNTIME=17 (or 18) picks a simulator with that iOS version when one is installed.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/.."

# Sharding. SHARD (1..SHARDS) and SHARDS pick a part of the iPhone UI test classes; with neither set, every test runs.
# With three shards the classes in shard_of below are split by weight (the onboarding, chat flow and tour classes are
# the heavy ones). A class not listed there is spread round-robin over the shards, so a new class always runs.
# SHARD_DRYRUN=1 prints the classes of the chosen shard (or of every shard) and stops.
SHARD="${SHARD:-}"; SHARDS="${SHARDS:-}"
shard_of() {  # class name -> fixed shard number, or nothing
  [ "$SHARDS" = 3 ] || return 0
  case "$1" in
    OnboardingTests|ChatActionsTests|LinkPreviewTests|VoiceNoteTests|TypingPresenceTests|ProfilePhotoTests) echo 1 ;;
    ChatFlowTests|ScreenshotTourTests|ContactLinkTests|SettingsTests|CallFlowTests) echo 2 ;;
    ChatMedia2Tests|AccessibilityTests|GroupMessagesTests|GroupInfoTests|DisappearingMessagesTests|ChatListActionsTests|ProfileNameTests|ScreenshotTests|NotificationServiceTests|LinkingTests|LaunchTests|GroupCreateTests|ChatMediaTests|CallInfoSheetUITests|AppLockTests) echo 3 ;;
  esac
}
# Prints "<shard> <class>" for every UI test class of the iPhone target.
assign_classes() {
  local i=0 c n
  for c in $(grep -hE '^[[:space:]]*(final )?class [A-Za-z0-9_]+ *: *XCTestCase' AppUITests/iOS/*.swift AppUITests/Shared/*.swift 2>/dev/null \
      | sed -E 's/^[[:space:]]*(final )?class ([A-Za-z0-9_]+).*/\2/' | sort -u); do
    n=$(shard_of "$c")
    if [ -z "$n" ]; then n=$(( i % SHARDS + 1 )); i=$((i + 1)); fi
    echo "$n $c"
  done
}
ONLY=()
if [ -n "$SHARD" ] || [ -n "$SHARDS" ]; then
  [ -n "$SHARD" ] && [ -n "$SHARDS" ] && [ "$SHARD" -ge 1 ] && [ "$SHARD" -le "$SHARDS" ] || { echo "SHARD must be 1..SHARDS" >&2; exit 2; }
  ALL=$(assign_classes)
  [ -n "$ALL" ] || { echo "No UI test classes found" >&2; exit 2; }
  if [ "${SHARD_DRYRUN:-}" = 1 ]; then echo "$ALL"; exit 0; fi
  # Every class must land in a shard from 1 to SHARDS.
  bad=$(echo "$ALL" | awk -v n="$SHARDS" '$1 < 1 || $1 > n { print $2 }')
  [ -z "$bad" ] || { echo "Classes in no shard: $bad" >&2; exit 2; }
  for c in $(echo "$ALL" | awk -v s="$SHARD" '$1 == s { print $2 }'); do ONLY+=("-only-testing:AppiOSUITests/$c"); done
  [ ${#ONLY[@]} -gt 0 ] || { echo "Shard $SHARD has no classes" >&2; exit 2; }
  echo "Shard $SHARD of $SHARDS: ${ONLY[*]}"
fi

# The app links CallMedia, whose RNNoise model weights are not committed.
Packages/CallMedia/scripts/fetch-rnnoise-model.sh

xcodegen generate --spec project.yml

# shellcheck source=pick-ios-sim.sh
source "$HERE/pick-ios-sim.sh"
UDID=$(pick_ios_sim -project App.xcodeproj -scheme AppiOS)

# Boot and wait first: XCTest against a still-booting simulator fails to initialize UI testing.
xcrun simctl boot "$UDID" || true
xcrun simctl bootstatus "$UDID" -b

RESULT="${RUNNER_TEMP:-/tmp}/ios-ui${SHARD:+-$SHARD}.xcresult"
rm -rf "$RESULT"

# Hang watch. A frozen app otherwise shows up only as a UI test that timed out. Each time XCTest reports that the
# app did not settle, this takes a sample of the app, and the main thread's stack is printed when the script ends.
# Debug builds also write the chat screen's counters to a file from a background thread (ChatDebug in the app), so
# the file is current even while the main thread is stuck. It is copied before and after the sample: the two copies
# show what is still counting up.
LOG="${RUNNER_TEMP:-/tmp}/ios-ui.log"
HANGS="${RUNNER_TEMP:-/tmp}/ios-hangs"
rm -rf "$HANGS" "$LOG"; mkdir -p "$HANGS"; : > "$LOG"
copy_counters() {
  newest=$(ls -t "$HOME/Library/Developer/CoreSimulator/Devices/$UDID"/data/Containers/Data/Application/*/tmp/chat-debug-counters.txt 2>/dev/null | head -1 || true)
  if [ -n "$newest" ]; then cp "$newest" "$1" || true; fi
  return 0
}
(
  set +e
  seen=0; taken=0
  while sleep 5; do
    n=$(grep -c "idle notification not received" "$LOG" 2>/dev/null)
    [ "${n:-0}" -gt "$seen" ] || continue
    seen=$n
    [ "$taken" -lt 4 ] || continue
    pid=$(pgrep -f "Devices/$UDID/.*/App\.app/App" | head -1)
    [ -n "$pid" ] || continue
    taken=$((taken + 1))
    copy_counters "$HANGS/hang-$taken.counters-before.txt"
    sample "$pid" 3 -file "$HANGS/hang-$taken.txt" >/dev/null 2>&1
    copy_counters "$HANGS/hang-$taken.counters-after.txt"
  done
) &
WATCH=$!
show_hangs() {
  kill "$WATCH" 2>/dev/null || true
  wait "$WATCH" 2>/dev/null || true
  set +e
  shown=0
  for f in "$HANGS"/hang-[0-9].txt "$HANGS"/hang-[0-9][0-9].txt; do
    [ -f "$f" ] || continue
    shown=1
    echo "=== The app did not settle. Sample $f ==="
    for c in "${f%.txt}.counters-before.txt" "${f%.txt}.counters-after.txt"; do
      [ -f "$c" ] || continue
      echo "--- Chat counters and traces, $(basename "$c")"
      sed -n '1,90p' "$c" | cut -c1-400
      if grep -q '^row height: ' "$c"; then
        echo "--- Row heights (-chatScrollProbe): changes per row, most first"
        grep '^row height: ' "$c" | awk '{n[$3]++; last[$3]=$4} END {for (r in n) print n[r], r, "last", last[r]}' | sort -rn | sed -n '1,12p'
        echo "--- Row heights, last 60 changes"
        grep '^row height: ' "$c" | tail -60 | cut -c1-120
      fi
    done
    echo "--- The app's own frames on any thread, most samples first"
    grep -E "\(in (App|App\.debug\.dylib|AppCore|Messaging|LocalStore)\)" "$f" \
      | sed -E 's/^[ +!:|]*[0-9]+ //; s/ +\+ [0-9]+ +\[0x[0-9a-f]+\]//' | sort | uniq -c | sort -rn | sed -n '1,60p' | cut -c1-260
    echo "--- Busiest frames"
    sed -n '/^Sort by top of stack/,/^$/p' "$f" | sed -n '1,25p' | cut -c1-200
    echo "--- Main thread, first 60 frames"
    sed -n '/^Call graph:/,$p' "$f" | sed -n '1,60p' | cut -c1-200
    # The first 60 frames end inside one branch. This lists every branch of the main thread that has at least a
    # twentieth of its samples, as "depth samples frame", so the other things the loop runs can be seen.
    echo "--- Main thread, branches with 5% of the samples or more"
    sed -n '/^Call graph:/,$p' "$f" | awk '
      /^    [0-9]+ Thread_/ { threads++; if (threads == 1) total = $1 }
      threads == 1 {
        line = $0
        match(line, /^[ +!:|]*/)
        depth = int(RLENGTH / 2)
        line = substr(line, RLENGTH + 1)
        count = line + 0
        if (count * 20 >= total) {
          sub(/^[0-9]+ /, "", line)
          sub(/ +\[0x[0-9a-fx,.]+\].*$/, "", line)
          sub(/ \+ [0-9,.]+$/, "", line)
          print depth, count, line
        }
      }' | sed -n '1,260p' | cut -c1-190
  done
  if [ "$shown" = 0 ] && ls "$HANGS"/*.counters-*.txt >/dev/null 2>&1; then
    echo "=== The app did not settle, but sample produced no file. Counters only: ==="
    for c in "$HANGS"/*.counters-*.txt; do echo "--- $(basename "$c")"; sed -n '1,90p' "$c" | cut -c1-400; done
  fi
  return 0
}
trap show_hangs EXIT

# Failing tests and build errors are also posted as GitHub annotations (at most 20), which can be read without
# access to the job log.
if ! xcodebuild -project App.xcodeproj -scheme AppiOS -destination "id=$UDID" \
  -configuration Debug -resultBundlePath "$RESULT" CODE_SIGNING_ALLOWED=NO ${ONLY[@]+"${ONLY[@]}"} test 2>&1 | tee "$LOG"; then
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    grep -E "error:|Test Case .* failed|\*\* TEST FAILED|\*\* BUILD FAILED" "$LOG" | sort -u | head -20 |
      sed -e "s|${GITHUB_WORKSPACE:-/nonexistent}/||g" -e 's/%/%25/g' | while IFS= read -r line; do echo "::error::$line"; done
  fi
  exit 1
fi

# The notification service extension must be embedded and declare the right extension point.
. "$HERE/lib-nse.sh"
check_nse AppiOS "id=$UDID" "PlugIns/*.appex/Info.plist"
check_app_ids AppiOS "id=$UDID" "Info.plist" "" "PlugIns/*.appex/Info.plist" .nse
