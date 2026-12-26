#!/usr/bin/env bash
# shellcheck disable=SC2034
set -euo pipefail

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TARGET_SCRIPT="${TARGET_SCRIPT:-$ROOT_DIR/install_reality.sh}"

# shellcheck disable=SC1090
INSTALLER_SOURCE_ONLY=1 source "$TARGET_SCRIPT"

TMP_TEST_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_TEST_DIR"' EXIT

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

# 1. Port and host validators
assert_eq "$(normalize_port 443)" "443" "port 443"
assert_eq "$(normalize_port 00443)" "443" "leading zeroes stripped"
assert_eq "$(normalize_port 65535)" "65535" "port max"
assert_fail "port 0" normalize_port 0
assert_fail "port 65536" normalize_port 65536
assert_fail "port non-numeric" normalize_port abc

normalize_hy2_ports "443,30000-30010,30005-30020"
assert_eq "$HY2_PORTS_JSON" '["443:443","30000:30020"]' "hy2 intervals merged"
assert_eq "$HY2_PORT_COUNT" "22" "hy2 port count"
assert_eq "$HY2_SINGLE_PORT" "443" "hy2 single port"
assert_fail "hy2 reversed range" normalize_hy2_ports "30020-30010"

validate_host "example.com" SERVER_IP
validate_host "2001:db8::1" SERVER_IP
assert_fail "bracketed ipv6 rejected" validate_host "[2001:db8::1]" SERVER_IP
validate_install_mode reality
validate_install_mode hy2
assert_fail "unknown mode rejected" validate_install_mode ss

# 2. Version comparison & required core version
core_version_ge "1.14.0" "1.12.0"
core_version_ge "1.12.0" "1.12.0"
assert_fail "older version fails" core_version_ge "1.11.9" "1.12.0"

MODE=hy2 HY2_OBFS=gecko MIN_CORE_VERSION=1.12.0
assert_eq "$(required_core_version)" "1.14.0" "gecko bumps required version to 1.14.0"
MODE=reality MIN_CORE_VERSION=1.12.0
assert_eq "$(required_core_version)" "1.12.0" "reality keeps 1.12.0"

# 3. init_settings across singbox & lean modes
(
  MODE=reality CORE_IMPL=singbox SERVER_IP=198.51.100.10 ACTUAL_LISTEN_PORT=443 LISTEN_PORT=443
  init_settings
  assert_eq "$LISTEN_ADDR" "0.0.0.0" "default listen addr"
  assert_eq "$MIN_CORE_VERSION" "1.12.0" "default min core version"
)
(
  MODE=hy2 CORE_IMPL=lean HY2_CERT_MODE=self SERVER_IP=198.51.100.10 HY2_LISTEN_PORT=8443
  assert_fail "lean hy2 rejects self-signed cert" init_settings
)
(
  MODE=hy2 CORE_IMPL=lean HY2_CERT_MODE=le HY2_SNI=hy2.example.com ACME_EMAIL=ops@example.com
  SERVER_IP=198.51.100.10 HY2_LISTEN_PORT=8443 HY2_SERVER_PORTS=8443,30000-30005
  init_settings
  assert_eq "$HY2_PORT_COUNT" "7" "lean hy2 settings normalized"
)

# 4. Low-memory detection (64MB VPS simulation)
(
  mem_kb=0
  INSTALL_MEMORY_MB=64
  detect_install_memory
  assert_eq "$LOW_MEMORY" "1" "64MB sets LOW_MEMORY=1"
  if (( mem_kb <= 0 || mem_kb > 65536 )); then
    printf 'FAIL [64MB mem_kb]: expected <=65536, got %s\n' "$mem_kb" >&2
    exit 1
  fi
)

# 5. Path canonicalization & mount fs detection (exercises BusyBox fallback on Alpine)
mkdir -p "$TMP_TEST_DIR/real_dir"
ln -s "$TMP_TEST_DIR/real_dir" "$TMP_TEST_DIR/link_dir"
canon=$(canonical_path_for_policy "$TMP_TEST_DIR/link_dir/nonexistent/file.log")
expected_prefix=$(canonical_path_for_policy "$TMP_TEST_DIR/real_dir")
assert_eq "$canon" "$expected_prefix/nonexistent/file.log" "canonical_path_for_policy resolves symlink parent"
filesystem_type_for_path "$TMP_TEST_DIR" >/dev/null

# 6. Config generation and merge_candidate in isolated temp dir
(
  cat > "$TMP_TEST_DIR/fake-sing-box" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod 755 "$TMP_TEST_DIR/fake-sing-box"

  BIN="$TMP_TEST_DIR/fake-sing-box"
  CONFIG_DIR="$TMP_TEST_DIR/cfg"
  CONFIG_FILE="$CONFIG_DIR/config.json"
  mkdir -p "$CONFIG_DIR"

  cat > "$CONFIG_FILE" <<'EXISTING'
{
  "inbounds": [
    {"type": "vless", "tag": "hytvless", "listen": "0.0.0.0", "listen_port": 1111},
    {"type": "socks", "tag": "custom-keep", "listen": "127.0.0.1", "listen_port": 1080}
  ],
  "route": {
    "rules": [
      {"action": "sniff"},
      {"outbound": "direct", "domain_suffix": ["example.org"]}
    ]
  }
}
EXISTING

  MODE=reality CORE_IMPL=singbox SERVER_IP=198.51.100.10 LISTEN_ADDR=0.0.0.0
  LISTEN_PORT=443 ACTUAL_LISTEN_PORT=443 UUID=11111111-1111-1111-1111-111111111111
  REALITY_SERVER_NAME=addons.mozilla.org REALITY_DEST_HOST=addons.mozilla.org REALITY_DEST_PORT=443
  PRIVATE_KEY=privkey PUBLIC_KEY=pubkey SHORT_ID=abcd1234
  LOG_FILE_DISABLED=1

  build_nodes
  merge_candidate "$NEW_INBOUNDS" "$TMP_TEST_DIR/merged.json"

  assert_eq "$(jq -r '[.inbounds[].tag] | join(",")' "$TMP_TEST_DIR/merged.json")" "custom-keep,hytvless" "preserves unrelated inbound and replaces hytvless"
  assert_eq "$(jq -r '.inbounds[] | select(.tag=="hytvless") | .listen_port' "$TMP_TEST_DIR/merged.json")" "443" "updated hytvless listen_port"
  assert_eq "$(jq -r '.log.disabled' "$TMP_TEST_DIR/merged.json")" "true" "low-memory log policy disables file logging"
  assert_eq "$(jq -r '[.route.rules[] | select(.action=="reject" and .ip_is_private==true)] | length' "$TMP_TEST_DIR/merged.json")" "1" "private IP reject rule injected"
)

# 7. uri_escape & lean_arch
assert_eq "$(uri_escape "node name+1")" "node%20name%2B1" "uri_escape"
if [[ "$(uname -m)" == x86_64 ]]; then
  assert_eq "$(lean_arch xray)" "64" "lean_arch xray x86_64"
  assert_eq "$(lean_arch hysteria)" "amd64" "lean_arch hysteria x86_64"
else
  lean_arch xray >/dev/null
  lean_arch hysteria >/dev/null
fi

# 8. Shared REALITY renderer: sing-box and lean client generation, not hand-built JSON.
(
  MODE=reality SERVER_IP=198.51.100.10 NODE_NAME='Regression "node"'
  LISTEN_ADDR=0.0.0.0 LISTEN_PORT=443 ACTUAL_LISTEN_PORT=443
  UUID=11111111-1111-1111-1111-111111111111
  REALITY_SERVER_NAME=addons.mozilla.org REALITY_DEST_HOST=addons.mozilla.org REALITY_DEST_PORT=443
  PRIVATE_KEY=server-private-marker PUBLIC_KEY=client-public-marker
  CONFIG_DIR="$TMP_TEST_DIR/output-config"
  mkdir -p "$CONFIG_DIR"

  # Only validate that prepare_outputs passes readable JSON configs to the core.
  # This stub does not claim to test protocol compatibility or real core checks.
  BIN="$TMP_TEST_DIR/output-check"
  cat > "$BIN" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 3 && "$1" == check && "$2" == -c ]]
jq -e 'type == "object" and (.outbounds | type == "array")' "$3" >/dev/null
STUB
  chmod 755 "$BIN"

  for CORE_IMPL in singbox lean; do
    for SHORT_ID in 0012 1234 '' abcdef09; do
      WORK_DIR="$TMP_TEST_DIR/output-$CORE_IMPL-${SHORT_ID:-empty}"
      mkdir -p "$WORK_DIR"
      if [[ "$CORE_IMPL" == singbox ]]; then
        build_nodes
      else
        lean_client_configs "$WORK_DIR/lean-client"
        assert_eq "$(jq -c . "$WORK_DIR/lean-client/client-outbounds.json")" "$CLIENT_OUTBOUNDS" "lean persisted selected outbounds"
      fi
      before=$(jq -c . <<< "$CLIENT_OUTBOUNDS")
      output=$(render_node_output)
      yaml=$(sed -n '/^- name: /,/^  network: tcp/p' <<< "$output")
      expected=$(printf '%s\n' \
        '- name: "Regression \"node\""' \
        '  type: vless' \
        '  server: "198.51.100.10"' \
        '  port: 443' \
        '  uuid: "11111111-1111-1111-1111-111111111111"' \
        '  flow: xtls-rprx-vision' \
        '  tls: true' \
        '  servername: "addons.mozilla.org"' \
        '  client-fingerprint: chrome' \
        '  reality-opts:' \
        '    public-key: "client-public-marker"' \
        "    short-id: \"$SHORT_ID\"" \
        '    support-x25519mlkem768: true' \
        '  network: tcp')
      assert_eq "$yaml" "$expected" "$CORE_IMPL REALITY YAML short-id=$SHORT_ID"
      assert_eq "$(jq -c . <<< "$CLIENT_OUTBOUNDS")" "$before" "renderer leaves client JSON unchanged"
      jq -e --arg sid "$SHORT_ID" '
        .[0].tls.utls.fingerprint == "chrome" and
        .[0].tls.reality.short_id == $sid and
        (.[0].tls.reality.short_id | type == "string") and
        ([.. | objects | has("support-x25519mlkem768")] | any | not)
      ' <<< "$CLIENT_OUTBOUNDS" >/dev/null
      prepare_outputs
      assert_eq "$(< "$WORK_DIR/outputs/node_output.txt")" "$output" "$CORE_IMPL saved node output"
      assert_eq "$(jq -c . "$WORK_DIR/outputs/client-outbounds.json")" "$before" "saved outbounds unchanged"
      assert_eq "$(jq -c '[.outbounds[] | select(.type == "vless")]' "$WORK_DIR/outputs/client.json")" "$before" "full profile REALITY outbound unchanged"
      assert_eq "$(jq -c . "$WORK_DIR/outputs/client-reality.json")" "$(jq -c . "$WORK_DIR/outputs/client.json")" "protocol profile unchanged"
      if grep -q 'server-private-marker\|support-x25519mlkem768' "$WORK_DIR/outputs/"*.json; then
        printf 'FAIL [client JSON]: private key or Mihomo-only field leaked\n' >&2
        exit 1
      fi
    done
  done

  # The shared renderer must not attach REALITY YAML/options to HY2 outputs.
  MODE=hy2 HY2_CERT_MODE=le HY2_SNI=hy2.example.com
  HY2_LISTEN_PORT=8443 HY2_SERVER_PORTS=8443 HY2_PORTS_JSON='["8443:8443"]'
  HY2_PORT_COUNT=1 HY2_SINGLE_PORT=8443 HY2_HOP_INTERVAL=30s
  HY2_PASSWORD=hy2-password HY2_OBFS=none HY2_OBFS_PASSWORD=''
  HY2_MASQUERADE_HTML=hello HY2_KEY=server-key-path LOW_MEMORY=0
  HY2_CERT="$TMP_TEST_DIR/dummy-cert.pem"
  printf '%s\n' 'dummy certificate; not used for a handshake' > "$HY2_CERT"
  for CORE_IMPL in singbox lean; do
    WORK_DIR="$TMP_TEST_DIR/output-hy2-$CORE_IMPL"
    mkdir -p "$WORK_DIR"
    if [[ "$CORE_IMPL" == singbox ]]; then
      build_nodes
    else
      lean_client_configs "$WORK_DIR/lean-client"
    fi
    before=$(jq -c . <<< "$CLIENT_OUTBOUNDS")
    output=$(render_node_output)
    if grep -q 'reality-opts:\|support-x25519mlkem768\|Clash / Mihomo YAML' <<< "$output"; then
      printf 'FAIL [HY2 output]: REALITY YAML leaked\n' >&2
      exit 1
    fi
    grep -q 'HY2 (none): JSON is authoritative' <<< "$output"
    prepare_outputs
    assert_eq "$(< "$WORK_DIR/outputs/node_output.txt")" "$output" "$CORE_IMPL saved HY2 output"
    assert_eq "$(jq -c . "$WORK_DIR/outputs/client-outbounds.json")" "$before" "$CORE_IMPL HY2 JSON unchanged"
  done
)

# Regression check: both sing-box and lean install paths call enable_pubkey_auth.
grep -qE '^[[:space:]]*enable_pubkey_auth([[:space:]]|$)' "$ROOT_DIR/src/10_lean_core.sh"
grep -qE '^[[:space:]]*enable_pubkey_auth([[:space:]]|$)' "$ROOT_DIR/src/99_main.sh"
declare -f enable_pubkey_auth | grep -q 'sshd -T -C user=root -f'

# Run the real shownode subprocess/registry tests; Windows explicitly skips fcntl integration.
python3 -I "$ROOT_DIR/tests/shownode_tests.py"

printf 'All unit tests passed (%s).\n' "$(uname -s)"
