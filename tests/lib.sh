#!/usr/bin/env bash
# Helpers shared by the release checks. Source this file, do not run it.

FAILED=0

pass() { printf 'ok    %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; FAILED=$((FAILED + 1)); }
skip() { printf 'skip  %s\n' "$*"; }

# check DESCRIPTION COMMAND...: passes when the command exits with 0.
check() {
  local what="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}

# contains TEXT NEEDLE: fixed-string match.
contains() { grep -qF -- "$2" <<<"$1"; }

# expect_contains DESCRIPTION TEXT NEEDLE
expect_contains() {
  if contains "$2" "$3"; then
    pass "$1"
  else
    fail "$1 (wanted: $3)"
    printf '      got: %s\n' "$(head -c 600 <<<"$2")" >&2
  fi
}

expect_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (wanted: $3, got: $2)"; fi
}

# json_get FILE PYTHON_EXPRESSION: evaluates the expression with the parsed document in `d`.
json_get() {
  python3 -I - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))
PY
}

finish() {
  echo
  if [ "$FAILED" -ne 0 ]; then
    printf '%d check(s) failed\n' "$FAILED" >&2
    exit 1
  fi
  echo "all checks passed"
}

sha_verify() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 -c "$@"; else sha256sum -c "$@"; fi
}
