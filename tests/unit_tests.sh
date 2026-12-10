#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

# shellcheck disable=SC1091
INSTALLER_SOURCE_ONLY=1 source "$ROOT_DIR/install_reality.sh"

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'FAIL [%s]: expected %q, got %q\n' "$label" "$expected" "$actual" >&2
    exit 1
  fi
}

assert_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL [%s]: expected failure, got exit 0\n' "$label" >&2
    exit 1
  fi
}

# normalize_port
assert_eq "$(normalize_port 443)" "443" "port 443"
assert_eq "$(normalize_port 00443)" "443" "leading zeroes stripped"
assert_eq "$(normalize_port 65535)" "65535" "port max"
assert_fail "port 0" normalize_port 0
assert_fail "port 65536" normalize_port 65536
assert_fail "port non-numeric" normalize_port abc

# normalize_hy2_ports
normalize_hy2_ports "443,30000-30010,30005-30020"
assert_eq "$HY2_PORTS_JSON" '["443:443","30000:30020"]' "hy2 intervals merged"
assert_eq "$HY2_PORT_COUNT" "22" "hy2 port count"
assert_eq "$HY2_SINGLE_PORT" "443" "hy2 single port"
assert_fail "hy2 reversed range" normalize_hy2_ports "30020-30010"

# validate_host & validate_install_mode
validate_host "example.com" SERVER_IP
validate_host "2001:db8::1" SERVER_IP
assert_fail "bracketed ipv6 rejected" validate_host "[2001:db8::1]" SERVER_IP
validate_install_mode reality
validate_install_mode hy2
assert_fail "unknown mode rejected" validate_install_mode ss

# core_version_ge
core_version_ge "1.14.0" "1.12.0"
core_version_ge "1.12.0" "1.12.0"
assert_fail "older version fails" core_version_ge "1.11.9" "1.12.0"

printf 'All unit tests passed.\n'
