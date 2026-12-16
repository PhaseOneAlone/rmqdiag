#!/usr/bin/env bash
# Checks the release assets without a cluster.
#   tests/verify-assets.sh DIR TAG
# DIR holds the four archives and SHA256SUMS exactly as attached to the release.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

dir="${1:?usage: verify-assets.sh DIR TAG}"
tag="${2:?usage: verify-assets.sh DIR TAG}"
ver="${tag#v}"
platforms="linux_amd64 linux_arm64 darwin_arm64 darwin_amd64"

dir="$(cd "$dir" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "== checksums"
expected_names="$(for p in $platforms; do echo "rmqdiag_${ver}_${p}.tar.gz"; done | sort)"
actual_files="$(cd "$dir" && ls -1 | sort)"
expect_eq "the release has exactly the four archives and SHA256SUMS" "$actual_files" "$(printf '%s\nSHA256SUMS\n' "$expected_names" | sort)"
listed="$(awk '{print $2}' "$dir/SHA256SUMS" | sort)"
expect_eq "SHA256SUMS lists exactly the four archives" "$listed" "$expected_names"
check "SHA256SUMS matches the archives" bash -c "cd '$dir' && . '$here/lib.sh' && sha_verify SHA256SUMS"

echo "== archives"
for p in $platforms; do
  name="rmqdiag_${ver}_${p}"
  os="${p%_*}"
  arch="${p#*_}"
  out="$work/$p"
  mkdir -p "$out"
  if ! tar -xzf "$dir/$name.tar.gz" -C "$out"; then
    fail "$name.tar.gz extracts"
    continue
  fi
  root="$out/$name"
  check "$p: the archive has one top directory $name" test -d "$root"
  check "$p: rmqdiag is present and executable" test -x "$root/rmqdiag"
  if [ "$os" = linux ]; then
    check "$p: rmqdiag-agent is present and executable" test -x "$root/rmqdiag-agent"
    for f in rmqdiag-agent.service rmqdiag-sudoers agent.env.example rmqdiag.example.json; do
      check "$p: deploy/$f is present" test -s "$root/deploy/$f"
    done
    check "$p: nothing but rmqdiag, rmqdiag-agent and deploy" \
      test "$(ls -1 "$root" | sort | tr '\n' ' ')" = "deploy rmqdiag rmqdiag-agent "
    case "$arch" in
      amd64) want_file='ELF 64-bit.*x86-64' ;;
      arm64) want_file='ELF 64-bit.*(ARM aarch64|aarch64)' ;;
    esac
    for b in rmqdiag rmqdiag-agent; do
      kind="$(file -b "$root/$b" 2>/dev/null || true)"
      if grep -Eq "$want_file" <<<"$kind" && grep -q 'statically linked' <<<"$kind"; then
        pass "$p: $b is a static $arch ELF binary"
      else
        fail "$p: $b is a static $arch ELF binary (file says: $kind)"
      fi
    done
  else
    check "$p: nothing but rmqdiag" test "$(ls -1 "$root" | tr '\n' ' ')" = "rmqdiag "
    case "$arch" in
      amd64) want_arch='x86_64' ;;
      arm64) want_arch='arm64' ;;
    esac
    kind="$(file -b "$root/rmqdiag" 2>/dev/null || true)"
    if grep -q 'Mach-O 64-bit' <<<"$kind" && grep -q "$want_arch" <<<"$kind" && grep -q 'executable' <<<"$kind"; then
      pass "$p: rmqdiag is a $arch Mach-O executable"
    else
      fail "$p: rmqdiag is a $arch Mach-O executable (file says: $kind)"
    fi
  fi
done

echo "== contents of the binaries and deploy files"
# A release must not carry build-machine paths, internal host names or non-English texts.
python3 -I - "$work" "$platforms" <<'PY'
import os, re, sys
work, platforms = sys.argv[1], sys.argv[2].split()
bad_text = re.compile(rb"(?i)(/Users/|/home/[a-z]|yandex|arcadia|stefania|PSB-[0-9]|\bya\.make\b)")
cyrillic = re.compile(rb"(?:\xd0[\x90-\xbf]|\xd1[\x80-\x8f]){2,}[ ,.:;\-](?:\xd0[\x90-\xbf]|\xd1[\x80-\x8f]){2,}")  # two Cyrillic words in a row; Unicode tables inside the Go runtime hold lone letters
failures = 0
for p in platforms:
    base = os.path.join(work, p)
    for root, _, files in os.walk(base):
        for f in files:
            path = os.path.join(root, f)
            data = open(path, "rb").read()
            rel = os.path.relpath(path, work)
            for rx, what in ((bad_text, "an internal or build-machine trace"), (cyrillic, "non-English text")):
                m = rx.search(data)
                if m:
                    failures += 1
                    print(f"FAIL  {rel} contains {what}: {m.group(0)!r}", file=sys.stderr)
print("ok    no build paths, internal names or non-English text in binaries and deploy files" if not failures else "")
sys.exit(1 if failures else 0)
PY
if [ $? -ne 0 ]; then FAILED=$((FAILED + 1)); fi

# The AMQP client up to v0.7.1 was github.com/streadway/amqp.
amqp_dep="github.com/rabbitmq/amqp091-go"
case "$ver" in 0.[0-6].* | 0.7.0 | 0.7.1) amqp_dep="github.com/streadway/amqp" ;; esac
for p in linux_amd64 linux_arm64; do
  if command -v go >/dev/null 2>&1; then
    deps="$(go version -m "$work/$p/rmqdiag_${ver}_${p}/rmqdiag" 2>/dev/null | awk '$1=="dep"{print $2}' | sort | tr '\n' ' ')"
    expect_eq "$p: the only dependency is $amqp_dep" "$deps" "$amqp_dep "
  fi
done

echo "== the binary of this machine"
os="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) arch=unknown ;;
esac
native="$work/${os}_${arch}/rmqdiag_${ver}_${os}_${arch}"
if [ -x "$native/rmqdiag" ]; then
  expect_eq "rmqdiag version prints the release version" "$("$native/rmqdiag" version 2>&1)" "rmqdiag $ver"
  scen="$("$native/rmqdiag" scenario list 2>&1 | awk 'NR>1{print $1}' | sort | tr '\n' ' ')"
  expect_eq "scenario list is the documented list" "$scen" "$(sort "$here/expected-scenarios.txt" | tr '\n' ' ')"
  "$native/rmqdiag" status >/dev/null 2>&1
  expect_eq "rmqdiag without agents exits with 2 (invalid arguments)" "$?" "2"
  if [ -x "$native/rmqdiag-agent" ]; then
    expect_eq "rmqdiag-agent --version prints the release version" "$("$native/rmqdiag-agent" --version 2>&1)" "rmqdiag-agent $ver"
  fi
else
  skip "no binary for ${os}/${arch} in this release"
fi

finish
