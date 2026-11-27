#!/usr/bin/env bash
# Downloads a published release the way any visitor would (no credentials) and runs the asset checks.
#   tests/verify-published.sh TAG [OWNER/REPO]
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tag="${1:?usage: verify-published.sh TAG [OWNER/REPO]}"
repo="${2:-PhaseOneAlone/rmqdiag}"
ver="${tag#v}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

base="https://github.com/$repo/releases/download/$tag"
for f in SHA256SUMS $(for p in linux_amd64 linux_arm64 darwin_arm64 darwin_amd64; do echo "rmqdiag_${ver}_${p}.tar.gz"; done); do
  if ! curl -fsSL --retry 3 -o "$work/$f" "$base/$f"; then
    echo "FAIL  $f cannot be downloaded anonymously from $base" >&2
    exit 1
  fi
done
echo "downloaded 5 assets of $repo $tag anonymously"
bash "$here/verify-assets.sh" "$work" "$tag"
