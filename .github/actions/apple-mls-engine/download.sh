#!/usr/bin/env bash
set -euo pipefail
tag=$(scripts/apple-mls-release-tag.sh)
asset=MLSFFI-apple.zip
repo=${GITHUB_REPOSITORY:?}
# Branches with new engine inputs can still build and test before their first release.
if ! digest=$(gh api "repos/$repo/releases/tags/$tag" --jq '.assets[] | select(.name == "MLSFFI-apple.zip") | .digest'); then
  echo "::notice::MLS release $tag unavailable. Using the source build or its cache."
  exit 0
fi
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::Missing MLS release asset digest"; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
gh release download "$tag" --repo "$repo" --pattern "$asset" --dir "$work"
(cd "$work" && printf '%s  %s\n' "${digest#sha256:}" "$asset" | shasum -a 256 -c -)
framework=apps/apple/Packages/SecureMessaging/Artifacts/MLSFFI.xcframework
mkdir -p "$work/framework"
unzip -q "$work/$asset" -d "$work/framework"
test -s "$work/framework/Info.plist"
for slice in ios-arm64 ios-arm64-simulator macos-arm64_x86_64; do
  test -s "$work/framework/$slice/libmlsffi.a"
done
mkdir -p "$(dirname "$framework")"
mv "$work/framework" "$framework"
echo "installed=true" >> "$GITHUB_OUTPUT"
echo "Installed MLS framework from $tag"
