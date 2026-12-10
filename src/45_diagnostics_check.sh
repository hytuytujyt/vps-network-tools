# Module: 45_diagnostics_check.sh — Diagnostics bundle, HY2 listener probe & protocol self-check
# Reads: MODE, WORK_DIR, BIN, CONFIG_DIR, CONFIG_FILE, LISTEN_ADDR, ACTUAL_LISTEN_PORT, HY2_LISTEN_PORT, HY2_CERT_MODE, HY2_CERT, CLIENT_OUTBOUNDS, SERVICE_START_EPOCH
# Writes: diagnostic report files under CONFIG_DIR/WORK_DIR
# Provides: save_install_diagnostics, hy2_check_listener, probe_socks_ready, self_check_node, self_check

save_install_diagnostics() {
  local stage="$1" report log_path file
  [[ -n "${WORK_DIR:-}" ]] || return 1
  report=$(mktemp "$CONFIG_DIR/install-diagnostics.XXXXXX") || { _warn2 'Could not create a diagnostic file'; return 1; }
  {
    printf 'Stage: %s\nMode: %s\nTime: %s\n' "$stage" "$MODE" "$(date -Is)"
    for file in "$WORK_DIR"/service-start.log "$WORK_DIR"/probe-*.log; do
      [[ -f "$file" ]] || continue
      printf '\n--- %s ---\n' "${file##*/}"
      tail -c 16384 "$file"
    done
    if _cmd ss; then
      printf '\n--- listening UDP sockets ---\n'
      ss -H -lunp 2>&1 | tail -c 8192
    fi
    if _cmd journalctl && [[ -d /run/systemd/system ]]; then
      printf '\n--- sing-box journal since startup attempt ---\n'
      timeout 4 journalctl -u sing-box --since "@${SERVICE_START_EPOCH:-0}" --no-pager -n 60 2>&1 | tail -c 16384
    elif _cmd rc-service; then
      printf '\n--- OpenRC sing-box status ---\n'
      timeout 4 rc-service sing-box status 2>&1 | tail -c 4096
    fi
    log_path=$(jq -r '.log.output // empty' "$CONFIG_FILE" 2>/dev/null) || log_path=''
    if [[ "$log_path" == /var/log/* && "$log_path" != *'/../'* && "$log_path" != "$CONFIG_FILE" && ! -L "$log_path" && -f "$log_path" ]]; then
      printf '\n--- server log tail (may include earlier runs) ---\n'
      tail -c 16384 "$log_path"
    fi
    if [[ -r /sys/fs/cgroup/memory.events ]]; then
      printf '\n--- cgroup memory counters (cumulative) ---\n'
      grep -E '^(oom|oom_kill|oom_group_kill) ' /sys/fs/cgroup/memory.events || true
    fi
  } > "$report" 2>&1
  _warn2 "Private diagnostic log: $report"
}

hy2_check_listener() {
  local addr family pid sockets i
  # Canonicalising the address is only cosmetic; without python3 use it as given.
  addr="$LISTEN_ADDR"
  if _cmd python3; then
    addr=$(python3 -c 'import ipaddress, sys; print(ipaddress.ip_address(sys.argv[1]))' "$LISTEN_ADDR") || return 1
  fi
  case "$addr" in *:*) family=-6 ;; *) family=-4 ;; esac
  for ((i=0; i<8; i++)); do
    pid=$(core_application_pid sing-box "${BIN:-/usr/local/bin/sing-box}") || pid=''
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
      sockets=$(ss "$family" -H -lunp "sport = :$HY2_LISTEN_PORT" 2>&1) || sockets=''
      if awk -v addr="$addr" -v port="$HY2_LISTEN_PORT" -v owner="pid=$pid," '
        index($0, owner) && ($4==addr ":" port || $4=="[" addr "]:" port || ((addr=="0.0.0.0" || addr=="::") && $4=="*:" port)) {found=1}
        END {exit !found}
      ' <<< "$sockets"; then return 0; fi
      # An IPv6 wildcard socket can also handle IPv4 when IPV6_V6ONLY is off.
      if [[ "$addr" == 0.0.0.0 ]]; then
        sockets=$(ss -6 -H -lunpe "sport = :$HY2_LISTEN_PORT" 2>&1) || sockets=''
        if awk -v port="$HY2_LISTEN_PORT" -v owner="pid=$pid," '
          index($0, owner) && /v6only:0([[:space:]]|$)/ && ($4=="*:" port || $4=="[::]:" port) {found=1}
          END {exit !found}
        ' <<< "$sockets"; then return 0; fi
      fi
    fi
    sleep 1
  done
  return 1
}

probe_socks_ready() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

self_check_node() (
  # Subshell EXIT trap keeps diagnostic logs but always stops the probe client.
  local node="$1" tag port listener target conf log pid='' i code='' ready=0
  local egress_log
  tag=$(jq -r '.tag' <<< "$node")
  # The self-check pins the installed certificate, so it works even without a CA bundle on the VPS.
  if [[ "$tag" == hy2-out && "$HY2_CERT_MODE" == le ]]; then node=$(jq --rawfile pin "$HY2_CERT" '.tls.certificate=[$pin]' <<< "$node") || exit 1; fi
  port=$((20000 + RANDOM % 30000))
  listener="$ACTUAL_LISTEN_PORT"
  [[ "$tag" != hy2-out ]] || listener="$HY2_LISTEN_PORT"
  target="$LISTEN_ADDR"
  case "$target" in 0.0.0.0) target=127.0.0.1 ;; ::) target=::1 ;; esac
  conf=$(mktemp "$WORK_DIR/selfcheck.XXXXXX") || exit 1
  log="$WORK_DIR/probe-$tag-client.log"
  egress_log="$WORK_DIR/probe-$tag-http.log"
  trap '
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    rm -f "$conf"
  ' EXIT
  jq -n --argjson node "$node" --arg target "$target" --argjson listener "$listener" --argjson port "$port" '
    {log:{level:"warn"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$port}],outbounds:[($node|del(.server_ports,.hop_interval)|.server=$target|.server_port=$listener)],route:{final:$node.tag}}' > "$conf" || exit 1
  if ! "$BIN" check -c "$conf" > "$log" 2>&1; then
    _err2 "$tag: temporary client config check failed; protocol and egress not tested."
    exit 1
  fi
  "$BIN" run -c "$conf" >> "$log" 2>&1 & pid=$!
  for ((i=0; i<12; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    if probe_socks_ready "$port" && kill -0 "$pid" 2>/dev/null; then ready=1; break; fi
    sleep 1
  done
  if [[ "$ready" != 1 ]]; then
    if kill -0 "$pid" 2>/dev/null; then
      printf '%s\n' 'Temporary client was running but its SOCKS socket was not ready.' >> "$log"
    else
      if wait "$pid" 2>/dev/null; then code=0; else code=$?; fi
      pid=''
      printf 'Temporary client exited with status %s\n' "$code" >> "$log"
    fi
    _err2 "$tag: temporary SOCKS client did not start; protocol and egress not tested."
    exit 1
  fi
  # Production routing rejects private destinations. Never create a loopback
  # exception just for a probe; verify data transfer against public HTTPS below.
  for target in https://www.google.com/generate_204 https://cloudflare.com/cdn-cgi/trace https://www.baidu.com/favicon.ico; do
    printf '\nHTTPS target: %s\n' "$target" >> "$egress_log"
    code=$(curl -q --noproxy '' -sS --connect-timeout 5 -m 15 -x "socks5h://127.0.0.1:$port" -o /dev/null -w '%{http_code}' "$target" 2>> "$egress_log") || code=''
    printf 'HTTP status: %s\n' "${code:-unavailable}" >> "$egress_log"
    if [[ "$code" == 200 || "$code" == 204 ]]; then
      if [[ "$tag" == hy2-out ]]; then _ok2 'HY2 [2/3、3/3] 本机握手、认证与公网 HTTPS 数据转发通过。'
      else _ok2 "$tag handshake + HTTPS egress passed"; fi
      exit 0
    fi
  done
  if [[ "$tag" == hy2-out ]]; then
    _err2 'HY2 协议与 HTTPS 数据转发未验证：可能是握手、认证或外部网络失败；不能报告本机测试通过。'
    save_install_diagnostics 'hy2-external-https' || true
    exit 1
  fi
  _err2 "$tag handshake + HTTPS egress check failed."
  exit 1
)

self_check() {
  local node
  node=$(jq -ce 'select(type=="array" and length==1) | .[0]' <<< "$CLIENT_OUTBOUNDS") || return 1
  self_check_node "$node"
}

