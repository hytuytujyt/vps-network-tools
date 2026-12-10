# Module: 30_config_service.sh — Node config merging/backups, service lifecycle & system rollback
# Reads: MODE, WORK_DIR, BIN, CONFIG_DIR, CONFIG_FILE, LISTEN_ADDR, LISTEN_PORT, ACTUAL_LISTEN_PORT, HY2_*, REALITY_*, PRIVATE_KEY, PUBLIC_KEY, SHORT_ID, LOW_MEMORY, INSTALL_INIT, INSTALL_LIVE_BIN, LOG_FILE_DISABLED, SERVICE_LOG_DISABLED
# Writes: NEW_INBOUNDS, CLIENT_OUTBOUNDS, CONFIG_BACKUP, CONFIG_COMMITTED, CONFIG_WAS_PRESENT, INSTALL_ACTIVE, INSTALL_SNAPSHOTTED, INSTALL_STARTED, INSTALL_PATHS, INSTALL_PATH_ORIGINAL, INSTALL_PREVIOUS_BIN, INSTALL_PREVIOUS_HOP, INSTALL_HOP_SNAPSHOT, HY2_RC_DEP
# Provides: build_nodes, probe_hy2_support, validate_existing_config, merge_candidate, prune_config_backups, commit_candidate, backup_install_path, restore_install_*, install_service_file, snapshot_service*, change_service_state, enable_install_service, service_manager_is_running, core_service_binary, core_wait_stopped, service_is_running, restart_service, start_service, rollback_config, start_restored_service, rollback_install_system

build_nodes() {
  local rin rout hin hout version
  NEW_INBOUNDS='[]'; CLIENT_OUTBOUNDS='[]'
  if [[ "$MODE" == reality ]]; then
    rin=$(jq -cn --arg addr "$LISTEN_ADDR" --argjson port "$ACTUAL_LISTEN_PORT" --arg uuid "$UUID" --arg sni "$REALITY_SERVER_NAME" --arg dest "$REALITY_DEST_HOST" --argjson dp "$REALITY_DEST_PORT" --arg key "$PRIVATE_KEY" --arg sid "$SHORT_ID" '
      {type:"vless",tag:"hytvless",listen:$addr,listen_port:$port,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$dest,server_port:$dp},private_key:$key,short_id:[$sid]}}}') || return 1
    rout=$(jq -cn --arg ip "$SERVER_IP" --argjson port "$LISTEN_PORT" --arg uuid "$UUID" --arg sni "$REALITY_SERVER_NAME" --arg key "$PUBLIC_KEY" --arg sid "$SHORT_ID" '
      {type:"vless",tag:"reality-out",server:$ip,server_port:$port,uuid:$uuid,flow:"xtls-rprx-vision",tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:"chrome"},reality:{enabled:true,public_key:$key,short_id:$sid}}}') || return 1
    NEW_INBOUNDS=$(jq -cn --argjson n "$rin" '[$n]') || return 1
    CLIENT_OUTBOUNDS=$(jq -cn --argjson n "$rout" '[$n]') || return 1
  elif [[ "$MODE" == hy2 ]]; then
    hin=$(jq -cn --arg addr "$LISTEN_ADDR" --argjson p "$HY2_LISTEN_PORT" --arg pw "$HY2_PASSWORD" --arg obfs "$HY2_OBFS" --arg opw "$HY2_OBFS_PASSWORD" --arg sni "$HY2_SNI" --arg cert "$HY2_CERT" --arg key "$HY2_KEY" --arg masq "$HY2_MASQUERADE_HTML" '
      {type:"hysteria2",tag:"hythy2",listen:$addr,listen_port:$p,users:[{name:"mobile",password:$pw}],ignore_client_bandwidth:true,masquerade:{type:"string",status_code:200,headers:{"content-type":"text/html; charset=utf-8"},content:$masq},tls:{enabled:true,server_name:$sni,alpn:["h3"],certificate_path:$cert,key_path:$key}}
      + (if $obfs=="none" then {} else {obfs:{type:$obfs,password:$opw}} end)') || return 1
    if [[ "${LOW_MEMORY:-0}" == 1 ]]; then
      version=$(read_core_version "$BIN" 2>/dev/null) || version=''
      if [[ -n "$version" ]] && core_version_ge "$version" 1.14.0; then
        hin=$(jq -c '. + {stream_receive_window:2097152,connection_receive_window:8388608,max_concurrent_streams:256}' <<< "$hin") || return 1
      else
        _warn2 "sing-box ${version:-版本未知} 不支持 1.14+ HY2 接收窗口字段，跳过低内存 QUIC 参数；现有 BIN check 仍会执行。"
      fi
    fi
    hout=$(jq -cn --arg ip "$SERVER_IP" --argjson ports "$HY2_PORTS_JSON" --argjson count "$HY2_PORT_COUNT" --argjson single "$HY2_SINGLE_PORT" --arg hop "$HY2_HOP_INTERVAL" --arg pw "$HY2_PASSWORD" --arg obfs "$HY2_OBFS" --arg opw "$HY2_OBFS_PASSWORD" --arg sni "$HY2_SNI" --rawfile cert "$HY2_CERT" '
      {type:"hysteria2",tag:"hy2-out",server:$ip,password:$pw,tls:{enabled:true,server_name:$sni,alpn:["h3"],certificate:[$cert]}}
      + (if $count==1 then {server_port:$single} else {server_ports:$ports,hop_interval:$hop} end)
      + (if $obfs=="none" then {} else {obfs:{type:$obfs,password:$opw}} end)') || return 1
    # With a public CA certificate the client trusts system roots, so no pinned certificate is emitted.
    if [[ "$HY2_CERT_MODE" == le ]]; then hout=$(jq -c 'del(.tls.certificate)' <<< "$hout") || return 1; fi
    NEW_INBOUNDS=$(jq -cn --argjson n "$hin" '[$n]') || return 1
    CLIENT_OUTBOUNDS=$(jq -cn --argjson n "$hout" '[$n]') || return 1
  else
    validate_install_mode "$MODE"; return 1
  fi
}

probe_hy2_support() {
  [[ "$MODE" == hy2 ]] || return 0
  local probe="$WORK_DIR/hy2-feature.json"
  # This parses both inbound and client fields with the installed executable.
  # A check failure (including missing with_quic) never triggers core replacement.
  jq -n --argjson ins "$NEW_INBOUNDS" --argjson outs "$CLIENT_OUTBOUNDS" '{inbounds:[$ins[]|select(.type=="hysteria2")],outbounds:[$outs[]|select(.type=="hysteria2")]}' > "$probe" || return 1
  if ! "$BIN" check -c "$probe"; then
    die "HY2 $HY2_OBFS preflight failed; see the core's diagnostics above. HY2 requires a QUIC-enabled core, and Gecko requires a supporting 1.14+ build. The live core and server config have not been replaced."
    return 1
  fi
  # Probe the duration even for a single advertised port, where no hop is emitted.
  jq --arg hop "$HY2_HOP_INTERVAL" '.outbounds[0] |= (del(.server_port) + {server_ports:["443:444"],hop_interval:$hop})' "$probe" > "$WORK_DIR/hop-check.json" || return 1
  "$BIN" check -c "$WORK_DIR/hop-check.json" || { die 'HY2_HOP_INTERVAL rejected by sing-box'; return 1; }
  # Core currently accepts some nonpositive durations at parse time; Go duration
  # syntax is validated above, then this numeric check enforces a positive value.
  [[ "$HY2_HOP_INTERVAL" != -* && "$HY2_HOP_INTERVAL" =~ [1-9] ]] || return 1
}

validate_existing_config() {
  [[ ! -e "$CONFIG_FILE" ]] && return 0
  jq -e -s 'length==1 and (.[0] | type=="object" and ((has("inbounds")|not) or (.inbounds|type=="array")) and ((.inbounds // []) | all(.[]; type=="object")))' "$CONFIG_FILE" >/dev/null || { die "Malformed existing config; refusing to overwrite $CONFIG_FILE"; return 1; }
}

merge_candidate() {
  # $1 = all selected inbounds; only their exact tags are replaced.
  local nodes="$1" target="$2"
  jq -e 'type=="array" and length>0 and all(.[]; type=="object" and (.tag|type=="string" and length>0)) and (map(.tag)|length==(unique|length))' <<< "$nodes" >/dev/null || return 1
  validate_existing_config || return 1
  if [[ -e "$CONFIG_FILE" ]]; then
    jq --argjson nodes "$nodes" '
      .inbounds = ((.inbounds // [] | map(select(.tag as $tag | any($nodes[]; .tag == $tag) | not))) + $nodes)
      | .route = (.route // {})
      | if (.route | type) != "object" then error("route must be an object") else . end
      | .route.rules = (
          [{action:"sniff"},{action:"reject",ip_is_private:true}]
          + [(.route.rules // [])[] | select(
              ((.action // "") != "sniff") and
              (((.action // "") != "reject") or ((.ip_is_private // false) != true))
            )]
        )
    ' "$CONFIG_FILE" > "$target" || return 1
  else
    jq -n --argjson nodes "$nodes" '{log:{level:"warn",output:"/var/log/sing-box.log",timestamp:true},inbounds:$nodes,outbounds:[{type:"direct",tag:"direct"}],route:{rules:[{action:"sniff"},{action:"reject",ip_is_private:true}]}}' > "$target" || return 1
  fi
  apply_singbox_log_policy "$target" || return 1
  chmod 600 "$target" || return 1
  "$BIN" check -c "$target"
}

prune_config_backups() {
  local backup index newest_index keep
  local -a backups=()
  for backup in "$CONFIG_FILE".bak.*; do
    if [[ "$backup" == "$CONFIG_BACKUP" ]]; then continue; fi
    if [[ -f "$backup" || -L "$backup" ]]; then backups+=("$backup"); fi
  done

  # Keep this run's rollback copy and the two newest older backups.
  for ((keep=0; keep<2; keep++)); do
    newest_index=''
    if (( ${#backups[@]} == 0 )); then break; fi
    for index in "${!backups[@]}"; do
      if [[ -z "$newest_index" || "${backups[index]}" -nt "${backups[newest_index]}" ]]; then
        newest_index=$index
      fi
    done
    if [[ -z "$newest_index" ]]; then break; fi
    unset "backups[$newest_index]"
  done

  for backup in "${backups[@]}"; do
    if ! rm -f -- "$backup"; then _warn2 "Could not remove old backup: $backup"; fi
  done
}

commit_candidate() {
  local candidate="$1"
  CONFIG_BACKUP=''; CONFIG_WAS_PRESENT=0
  if [[ -e "$CONFIG_FILE" ]]; then
    CONFIG_WAS_PRESENT=1
    CONFIG_BACKUP=$(mktemp "$CONFIG_FILE.bak.XXXXXX") || return 1
    cp -p "$CONFIG_FILE" "$CONFIG_BACKUP" || return 1
    chmod 600 "$CONFIG_BACKUP"
    # cp -p keeps the old mtime; refresh it so "newest" really means "latest backup".
    touch "$CONFIG_BACKUP"
    prune_config_backups
  fi
  # Arm rollback before the rename so a disconnect cannot leave it untracked.
  CONFIG_COMMITTED=1
  if ! mv -fT -- "$candidate" "$CONFIG_FILE"; then CONFIG_COMMITTED=0; return 1; fi
}

backup_install_path() {
  local path="$1" method="${2:-copy}" index=0 original=absent backup
  index=${#INSTALL_PATHS[@]}
  backup="$WORK_DIR/system-backup/$index"
  mkdir -p "$WORK_DIR/system-backup" || return 1
  if [[ -e "$path" || -L "$path" ]]; then
    [[ -f "$path" || -L "$path" ]] || { die "Cannot replace system file: $path"; return 1; }
    if [[ "$method" != link || -L "$path" ]] || ! ln -P -- "$path" "$backup" 2>/dev/null; then
      cp -a -- "$path" "$backup" || return 1
    fi
    original=present
  fi
  # Index, original presence and destination for manual recovery.
  printf '%s\t%s\t%s\n' "$index" "$original" "$path" >> "$WORK_DIR/system-backup/paths.tsv" || return 1
  INSTALL_PATH_ORIGINAL+=("$original")
  INSTALL_PATHS+=("$path")
}

restore_install_path() {
  local path="$1" backup="$2" original="$3" tmp status=0
  if [[ "$original" == present ]]; then
    [[ -e "$backup" || -L "$backup" ]] || return 1
    # The install may have failed before the old hard-linked binary was replaced.
    if [[ ! -L "$backup" && ! -L "$path" && "$backup" -ef "$path" ]]; then return 0; fi
    tmp=$(mktemp -d "${path%/*}/.installer-restore.XXXXXX") || return 1
    if ! { ln -P -- "$backup" "$tmp/previous" 2>/dev/null || cp -a -- "$backup" "$tmp/previous"; } ||
       ! mv -fT -- "$tmp/previous" "$path"; then
      status=1
    fi
    if ! rm -rf -- "$tmp"; then
      _warn2 "Could not clean up $tmp"
      if [[ "$status" == 0 ]]; then status=2; fi
    fi
  else
    rm -f -- "$path" || status=1
  fi
  return "$status"
}

restore_install_paths() {
  local keep_hop_state="$1" i path backup status failures=0
  if (( ${#INSTALL_PATHS[@]} == 0 )); then return 0; fi
  # The return code combines cleanup (1), HY2 (2), and server file (4) failures.
  for ((i=${#INSTALL_PATHS[@]}-1; i>=0; i--)); do
    path=${INSTALL_PATHS[i]}
    if [[ "$keep_hop_state" == 1 && "$path" == /etc/hy2-hop/* ]]; then continue; fi
    backup="$WORK_DIR/system-backup/$i"
    status=0
    restore_install_path "$path" "$backup" "${INSTALL_PATH_ORIGINAL[i]}" || status=$?
    if [[ "$status" == 0 ]]; then continue; fi
    # Cleanup failures do not make the restored files unusable.
    if [[ "$status" == 2 ]]; then
      failures=$((failures | 1))
      continue
    fi
    _warn2 "Could not restore $path (backup entry: $backup)"
    case "$path" in
      /etc/systemd/system/multi-user.target.wants/*|/etc/runlevels/default/*)
        failures=$((failures | 1)) ;;
      /usr/local/sbin/hy2-hop|/etc/hy2-hop/*|/etc/systemd/system/hy2-hop.service|/etc/init.d/hy2-hop)
        failures=$((failures | 2)) ;;
      *) failures=$((failures | 4)) ;;
    esac
  done
  return "$failures"
}

install_service_file() {
  local source="$1" path="$2" mode="$3" tmp
  tmp=$(mktemp "${path%/*}/.installer-service.XXXXXX") || return 1
  if ! install -m "$mode" "$source" "$tmp" || ! backup_install_path "$path" || ! mv -fT -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

snapshot_service() {
  local seen
  for seen in "${INSTALL_SNAPSHOTTED[@]}"; do
    [[ "$seen" != "$1" ]] || return 0
  done
  snapshot_service_state "$1" || return 1
  INSTALL_SNAPSHOTTED+=("$1")
}

snapshot_service_state() {
  local name="$1" state attempt services init_script="/etc/init.d/$1"
  if [[ "$INSTALL_INIT" == systemd ]]; then
    for ((attempt=0; attempt<=5; attempt++)); do
      state=$(systemctl show -p LoadState -p ActiveState "$name.service") || {
        [[ "$state" == *'LoadState=not-found'* ]] && return 0
        return 1
      }
      [[ "$state" != *'LoadState=masked'* ]] || { die "$name is masked"; return 1; }
      case $'\n'"$state"$'\n' in
        *$'\nActiveState=active\n'*|*$'\nActiveState=reloading\n'*) INSTALL_ACTIVE+=("$name"); return 0 ;;
        *$'\nActiveState=inactive\n'*|*$'\nActiveState=failed\n'*) return 0 ;;
        *$'\nActiveState=activating\n'*|*$'\nActiveState=deactivating\n'*)
          if (( attempt == 5 )); then
            die "$name is still starting or stopping; retry after it settles"; return 1
          fi
          if (( attempt == 0 )); then _info2 "Waiting for $name to finish starting or stopping."; fi
          sleep 1 ;;
        *) die "Cannot snapshot $name service state: $state"; return 1 ;;
      esac
    done
  else
    services=$(rc-service --list) || { die "Cannot list OpenRC services to snapshot $name"; return 1; }
    case $'\n'"$services"$'\n' in
      *$'\n'"$name"$'\n'*) ;;
      *)
        if [[ -e "$init_script" || -L "$init_script" ]]; then
          die "OpenRC did not list $name, but $init_script exists"; return 1
        fi
        return 0 ;;
    esac
    state=0
    rc-service "$name" status >/dev/null 2>&1 || state=$?
    case "$state" in
      0) INSTALL_ACTIVE+=("$name") ;;
      1|3) ;;
      *) die "Cannot snapshot $name OpenRC service (status $state)"; return 1 ;;
    esac
  fi
}

change_service_state() {
  local action="$1" name="$2"
  if [[ "$INSTALL_INIT" == systemd ]]; then systemctl "$action" "$name.service" || return 1
  else rc-service "$name" "$action" 8>&- || return 1; fi
  if [[ "$action" == stop ]]; then
    case "$name" in sing-box|xray|hysteria) core_wait_stopped "$name" ;; *) return 0 ;; esac
  fi
}

enable_install_service() {
  local name="$1" link
  if [[ "$INSTALL_INIT" == systemd ]]; then
    local unit="/etc/systemd/system/$name.service"
    link="/etc/systemd/system/multi-user.target.wants/$name.service"
    if [[ -L "$link" && "$link" -ef "$unit" ]]; then return 0; fi
    mkdir -p "${link%/*}" && backup_install_path "$link" && ln -sfnT -- "$unit" "$link"
  else
    link="/etc/runlevels/default/$name"
    [[ -L "$link" ]] && return 0
    backup_install_path "$link" && rc-update add "$name" default
  fi
}

service_manager_is_running() {
  if [[ "$INSTALL_INIT" == systemd ]]; then systemctl is-active --quiet "$1.service"
  else rc-service "$1" status >/dev/null 2>&1; fi
}

core_service_binary() {
  if [[ "$1" == sing-box ]]; then printf '%s\n' "${INSTALL_LIVE_BIN:-${BIN:-/usr/local/bin/sing-box}}"
  else printf '/usr/local/bin/%s\n' "$1"; fi
}

core_wait_stopped() {
  # Scan all config-matching applications: ambiguity is not evidence of exit.
  local name="$1" bin config proc i found
  bin=$(core_service_binary "$name") || return 1
  config=$(core_service_config "$name") || return 1
  config=$(canonical_path_for_policy "$config") || return 1
  for ((i=0; i<8; i++)); do
    found=0
    for proc in /proc/[0-9]*; do
      if core_pid_matches "${proc##*/}" "$bin" "$config"; then found=1; break; fi
    done
    [[ "$found" != 0 ]] || return 0
    sleep 1
  done
  _warn2 "$name 服务停止后应用进程仍存在；拒绝继续覆盖文件。"
  return 1
}

service_is_running() {
  # hy2-hop is oneshot/remain-active: no application PID is expected.
  local name="$1" bin i
  case "$name" in
    sing-box|xray|hysteria)
      bin=$(core_service_binary "$name") || return 1
      for ((i=0; i<8; i++)); do
        if service_manager_is_running "$name" && core_application_pid "$name" "$bin" >/dev/null; then return 0; fi
        sleep 1
      done
      _warn2 "$name 未通过服务状态和应用 PID 检查。"
      return 1 ;;
    *) service_manager_is_running "$name" ;;
  esac
}

restart_service() {
  change_service_state restart sing-box || return 1
  if [[ "$INSTALL_INIT" == systemd ]]; then sleep 2; fi
  service_is_running sing-box
}

start_service() {
  local bin_path="$BIN" hy2_need='use net;' hy2_pre=''
  # `use net`, not `need net`: minimal containers often ship no net service at
  # all (this one has an empty boot runlevel), and a missing hard dependency
  # makes OpenRC refuse to start the service outright.
  # Carry the memory cap from main into the service definition, so a restart
  # does not bring the core back under Go's default (much larger) heap target.
  local go_env='' go_rc='' service_log='' log_path=/var/log/sing-box.log
  if [[ "${SERVICE_LOG_DISABLED:-${LOG_FILE_DISABLED:-0}}" == 1 || "${LOW_MEMORY:-0}" == 1 ]]; then
    service_log=$'StandardOutput=null\nStandardError=null'
    log_path=/dev/null
  fi
  if [[ -n "${GOMEMLIMIT:-}" ]]; then
    go_env="Environment=GOMEMLIMIT=$GOMEMLIMIT GOGC=${GOGC:-40}"
    go_rc="export GOMEMLIMIT=$GOMEMLIMIT GOGC=${GOGC:-40}"
  fi
  if [[ "${HY2_RC_DEP:-}" == hy2-hop ]]; then
    # Keep the OpenRC dependency whenever local HY2 forwarding is in use.
    hy2_need='use net hy2-hop;'
    hy2_pre='/usr/local/sbin/hy2-hop restore || return 1;'
  fi
  if [[ "$INSTALL_INIT" == systemd ]]; then
    mkdir -p /etc/systemd/system || return 1
    # Keep the existing one-time backup as well as this run's rollback copy.
    if [[ -f /etc/systemd/system/sing-box.service && ! -e /etc/systemd/system/sing-box.service.pre-installer ]]; then
      cp -p /etc/systemd/system/sing-box.service /etc/systemd/system/sing-box.service.pre-installer || return 1
      _info2 '现有 sing-box 服务已备份到 sing-box.service.pre-installer'
    fi
    cat > "$WORK_DIR/sing-box.service" <<EOF || return 1
[Unit]
Description=sing-box service
After=network.target
[Service]
$go_env
$service_log
ExecStart=$bin_path run -c $CONFIG_FILE
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF
    install_service_file "$WORK_DIR/sing-box.service" /etc/systemd/system/sing-box.service 644 &&
      enable_install_service sing-box && systemctl daemon-reload || return 1
  else
    mkdir -p /etc/init.d || return 1
    cat > "$WORK_DIR/sing-box.rc" <<EOF || return 1
#!/sbin/openrc-run
name="sing-box"
description="sing-box proxy service"
$go_rc
command="$bin_path"
command_args="run -c $CONFIG_FILE"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/\${RC_SVCNAME}.supervisor.pid"
output_log="$log_path"
error_log="$log_path"
depend() { $hy2_need after sing-box-node-switch; }
start_pre() {
  $hy2_pre
  if [ -x /usr/local/libexec/vps-network-tools/node-switch-restore ]; then
    /usr/local/libexec/vps-network-tools/node-switch-restore || return 1
  fi
}
EOF
    install_service_file "$WORK_DIR/sing-box.rc" /etc/init.d/sing-box 755 &&
      enable_install_service sing-box || return 1
  fi
  INSTALL_STARTED+=(sing-box)
  if [[ "${HY2_RC_DEP:-}" == hy2-hop || "${HY2_HOP_ACTIVE:-0}" == 1 ]]; then
    INSTALL_STARTED+=(hy2-hop)
  fi
  restart_service
}

rollback_config() {
  [[ "${CONFIG_COMMITTED:-0}" == 1 ]] || return 0
  if [[ "$CONFIG_WAS_PRESENT" == 1 ]]; then
    local restore
    restore=$(mktemp "$CONFIG_DIR/.rollback.XXXXXX") || return 1
    if ! cp -p "$CONFIG_BACKUP" "$restore" || ! mv -fT -- "$restore" "$CONFIG_FILE"; then
      rm -f -- "$restore"
      return 1
    fi
    _warn2 "Restored previous config from $CONFIG_BACKUP"
  else
    rm -f -- "$CONFIG_FILE" || return 1
  fi
  CONFIG_COMMITTED=0
}

start_restored_service() {
  change_service_state start "$1" || return 1
  if [[ "$1" == sing-box ]]; then sleep 2; fi
  service_is_running "$1"
}

rollback_install_system() {
  local name failed=0 server_files_failed=0 hop_failed=0 hop_rules_failed=0 reload_failed=0 path_failures=0
  local -A stop_failed=()
  # Stop services using the new definitions before restoring the previous files.
  for name in "${INSTALL_STARTED[@]}"; do
    if ! change_service_state stop "$name"; then
      _warn2 "Could not stop $name during rollback."
      failed=1
      stop_failed[$name]=1
      if [[ "$name" == hy2-hop ]]; then hop_failed=1; fi
    fi
  done
  if ! rollback_config; then
    _warn2 "Could not restore server config. Previous backup: ${CONFIG_BACKUP:-none}"
    server_files_failed=1; failed=1
  fi
  if [[ "${INSTALL_HOP_SNAPSHOT:-0}" == 1 ]] &&
     ! bash "$WORK_DIR/hy2-hop" rollback-rules "$WORK_DIR/hy2-rules-before.json"; then
    _warn2 '无法恢复之前的 HY2 转发规则。保留 /etc/hy2-hop/state.json 和 /etc/hy2-hop/nat.json 不变以供检查'
    _warn2 "The HY2 state may refer to a different UDP port than $CONFIG_FILE. Previous rules: $WORK_DIR/hy2-rules-before.json. Backup index: $WORK_DIR/system-backup/paths.tsv."
    hop_rules_failed=1; hop_failed=1; failed=1
  fi
  if (( ${#INSTALL_PATHS[@]} > 0 )); then
    restore_install_paths "$hop_rules_failed" || path_failures=$?
    if (( path_failures != 0 )); then failed=1; fi
    if (( path_failures & 2 )); then hop_failed=1; fi
    if (( path_failures & 4 )); then server_files_failed=1; fi
    if [[ "$INSTALL_INIT" == systemd ]] && ! systemctl daemon-reload; then
      _warn2 '无法重新加载之前的 systemd 服务定义'
      reload_failed=1; failed=1
    fi
  fi
  rollback_firewall || { _warn2 '无法删除此安装添加的所有防火墙规则'; failed=1; }
  INSTALL_LIVE_BIN="${INSTALL_PREVIOUS_BIN:-${BIN:-/usr/local/bin/sing-box}}"
  # INSTALL_ACTIVE alone still matters: a core displaced by stop_conflicting_cores
  # was snapshotted and stopped before anything was started, so a failure in that
  # window must still bring it back.
  if (( ${#INSTALL_STARTED[@]} > 0 || ${#INSTALL_ACTIVE[@]} > 0 )); then
    # Restore forwarding first when it was active before installation.
    for name in "${INSTALL_ACTIVE[@]}"; do
      if [[ "$reload_failed" == 1 ]]; then
        _warn2 "$name was not restarted because systemd could not reload its service definitions."
        continue
      fi
      if [[ "$name" == hy2-hop && ( "$hop_failed" == 1 || "$server_files_failed" == 1 ) ]]; then
        _warn2 "$name was not restarted because its previous forwarding or server configuration could not be restored."
        hop_failed=1
        continue
      fi
      if [[ "$name" != hy2-hop && ( "$server_files_failed" == 1 || "${stop_failed[$name]:-0}" == 1 ) ]]; then
        _warn2 "$name was not restarted because its previous files or process state could not be restored."
        continue
      fi
      if [[ "$name" == sing-box && "$hop_failed" == 1 && "${INSTALL_PREVIOUS_HOP:-0}" == 1 ]]; then
        _warn2 "$name was not restarted because its previous HY2 forwarding could not be restored."
        continue
      fi
      if ! start_restored_service "$name"; then
        _warn2 "$name did not return to its previous running state. Check its service logs."
        failed=1
        if [[ "$name" == hy2-hop ]]; then hop_failed=1; fi
      fi
    done
  fi
  return "$failed"
}

