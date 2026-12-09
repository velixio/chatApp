#!/usr/bin/env bash
set -euo pipefail
# No host: the app keeps its placeholder default server.
[ -n "$SERVER_HOST" ] || { echo "No server host set; keeping the default"; exit 0; }
[[ "$SERVER_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "::error::Bad server name"; exit 1; }
F=apps/android/app/src/main/kotlin/org/example/app/live/LivePlatform.kt
sed -i "s/DEFAULT_SERVER_HOST = \"[^\"]*\"/DEFAULT_SERVER_HOST = \"$SERVER_HOST\"/" "$F"
grep -F "DEFAULT_SERVER_HOST = \"$SERVER_HOST\"" "$F"
