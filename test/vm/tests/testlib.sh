#!/bin/bash
set -euo pipefail
# Sourced by every *_test.sh; run from the repository root.
passed=0
failed=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

t_pass() {
  passed=$((passed + 1))
}

t_fail() {
  failed=$((failed + 1))
  echo "FAIL: $1" >&2
}

t_eq() {
  if [ "$1" = "$2" ]; then
    t_pass
  else
    t_fail "$3 (expected '$1', got '$2')"
  fi
}

t_ok() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    t_pass
  else
    t_fail "$name"
  fi
}

t_fails() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    t_fail "$name"
  else
    t_pass
  fi
}

t_done() {
  echo "$passed passed, $failed failed"
  [ "$failed" -eq 0 ]
}
