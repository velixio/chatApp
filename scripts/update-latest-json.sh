#!/usr/bin/env bash
# Usage: update-latest-json.sh vX.Y.Z
# Rebuilds latest.json on the rolling release "app-latest" from the files attached to
# release <tag>, unless latest.json already names a newer version.
# Needs gh and jq, GH_TOKEN (the built-in GITHUB_TOKEN with contents: write) and GITHUB_REPOSITORY.
set -euo pipefail

tag="${1:?usage: update-latest-json.sh vX.Y.Z}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not an app version tag: $tag" >&2; exit 1; }
version="${tag#v}"

# Is $1 a higher X.Y.Z than $2?
newer() {
  local a b i
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    if ((10#${a[i]} != 10#${b[i]})); then
      ((10#${a[i]} > 10#${b[i]}))
      return
    fi
  done
  return 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Create the rolling release when missing.
if ! gh release view app-latest --repo "$repo" >/dev/null 2>&1; then
  gh release create app-latest --repo "$repo" --prerelease --title "Latest app links" \
    --notes "Machine-readable links to the newest app files. Do not delete."
fi

# Current version (missing or unreadable = update).
current=""
if gh release download app-latest --repo "$repo" --pattern latest.json --output "$work/current.json" 2>/dev/null; then
  current="$(jq -r '.version // empty' "$work/current.json" 2>/dev/null || true)"
fi
# The same version is allowed through: its Mac file may have been attached after the Android one.
if [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$version" != "$current" ]] && ! newer "$version" "$current"; then
  echo "latest.json already at $current; $version is not newer"
  exit 0
fi

gh release view "$tag" --repo "$repo" --json assets,publishedAt >"$work/release.json"
jq --arg v "$version" --arg tag "$tag" '
  def pick(suffix): [.assets[] | select(.name | endswith(suffix))] | first | if . then {url: .url, size: .size} else null end;
  { version: $v, tag: $tag, publishedAt: .publishedAt }
  + (pick("-android.apk") as $a | if $a then {android: $a} else {} end)
  + (pick("-mac.dmg") as $m | if $m then {mac: $m} else {} end)
' "$work/release.json" >"$work/latest.json"
cat "$work/latest.json"
gh release upload app-latest "$work/latest.json" --repo "$repo" --clobber
