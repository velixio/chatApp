#!/bin/bash
# Generates the Xcode project and runs the Mac UI tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/.."

# The app links CallMedia, whose RNNoise model weights are not committed.
Packages/CallMedia/scripts/fetch-rnnoise-model.sh

xcodegen generate --spec project.yml

RESULT="${RUNNER_TEMP:-/tmp}/mac-ui.xcresult"
rm -rf "$RESULT"
# The CI build is ad-hoc signed, and macOS refuses to launch an ad-hoc app that claims restricted entitlements
# (associated domains, push, keychain/app groups) without a provisioning profile: "Runningboard has returned
# error 5". So the test build signs without the entitlements files. The shipped build still uses them.
# Failing tests and build errors are also posted as GitHub annotations (at most 20), which can be read without
# access to the job log.
LOG="${RUNNER_TEMP:-/tmp}/mac-ui.log"
if ! xcodebuild -project App.xcodeproj -scheme AppMac -destination "platform=macOS" \
  -configuration Debug -resultBundlePath "$RESULT" CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_ENTITLEMENTS= test 2>&1 | tee "$LOG"; then
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    grep -E "error:|Test Case .* failed|\*\* TEST FAILED|\*\* BUILD FAILED" "$LOG" | sort -u | head -20 |
      sed -e "s|${GITHUB_WORKSPACE:-/nonexistent}/||g" -e 's/%/%25/g' | while IFS= read -r line; do echo "::error::$line"; done
  fi
  exit 1
fi

# The notification service extension must be embedded and declare the right extension point.
export APP_BUNDLE=Yapp.app
. "$HERE/lib-nse.sh"
check_nse AppMac "platform=macOS" "Contents/PlugIns/*.appex/Contents/Info.plist"
check_app_ids AppMac "platform=macOS" "Contents/Info.plist" .mac "Contents/PlugIns/*.appex/Contents/Info.plist" .mac.nse
