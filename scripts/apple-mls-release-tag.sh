#!/usr/bin/env bash
# Run from the repository root. Tag the Rust crate, packaging script and matching Swift bindings together.
set -euo pipefail
pkg=apps/apple/Packages/SecureMessaging
revision=${1:-HEAD}
inputs=()
for path in "$pkg/mlsffi" "$pkg/scripts/build-mlsffi.sh" "$pkg/Sources/MLSFFIBindings"; do
  inputs+=("$(git rev-parse --verify "$revision:$path")")
done
digest=$(printf '%s\n' "${inputs[@]}" | shasum -a 256 | cut -d' ' -f1)
echo "mls-apple-$digest"
