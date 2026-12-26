# Module: 10_lean_core.sh — Lean cores (Xray/Hysteria), log policy & process ownership checks
# Reads: MODE, CORE_IMPL, LOW_MEMORY, WORK_DIR, CONFIG_DIR, CONFIG_FILE, SERVER_IP, LISTEN_ADDR, LISTEN_PORT, ACTUAL_LISTEN_PORT, HY2_*, REALITY_SERVER_NAME, INSTALL_INIT, SKIP_SSH_SETUP
# Writes: LEAN_*, PRIVATE_KEY, PUBLIC_KEY, SHORT_ID, REALITY_DEST_HOST, REALITY_DEST_PORT, HY2_PASSWORD, HY2_OBFS_PASSWORD, CLIENT_OUTBOUNDS, LOG_FILE_DISABLED, SERVICE_LOG_DISABLED, LOGROTATE_NEEDED, INSTALL_STARTED, CONFIG_ACCEPTED, BIN
# Provides: lean_*, stage_lean_cores, canonical_path_for_policy, filesystem_type_for_path, configure_logging_policy, apply_singbox_log_policy, core_service_config, core_pid_matches, core_application_pid, core_service_definition_owned, core_owned_by_us, stop_conflicting_cores

# ---------------------------------------------------------------------------
# Lean cores: Xray for VLESS/Reality, standalone Hysteria for HY2.
# Both are single static binaries far smaller than sing-box, which is what
# makes a 64 MB cgroup viable. They are only used when CORE_IMPL=lean.
# ---------------------------------------------------------------------------

lean_arch() {
  # The two projects name their assets differently; return the right suffix.
  local kind="$1"
  case "$(uname -m)" in
    x86_64|amd64)  [[ "$kind" == xray ]] && printf '64\n' || printf 'amd64\n' ;;
    aarch64|arm64) [[ "$kind" == xray ]] && printf 'arm64-v8a\n' || printf 'arm64\n' ;;
    armv7l|armhf)  [[ "$kind" == xray ]] && printf 'arm32-v7a\n' || printf 'arm\n' ;;
    armv6l)        [[ "$kind" == xray ]] && printf 'arm32-v6\n' || printf 'arm\n' ;;
    i?86)          [[ "$kind" == xray ]] && printf '32\n' || printf '386\n' ;;
    riscv64)       printf 'riscv64\n' ;;
    *) die "Lean cores: unsupported architecture $(uname -m)"; return 1 ;;
  esac
}

lean_resolve_release() {
  # $1 kind. One API call; sets LEAN_TAG, LEAN_ASSET_NAME, LEAN_ASSET_URL,
  # LEAN_SHA. Everything is read from the release document itself, so tags that
  # contain a slash ("app/v2.14.0") are never interpolated into an API route,
  # and the download URL is the canonical one GitHub reports.
  local kind="$1" repo json arch name
  if [[ "$kind" == xray ]]; then repo='XTLS/Xray-core'; else repo='apernet/hysteria'; fi
  json=$(curl -fsSL --connect-timeout 10 -m 30 \
    "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || return 1
  LEAN_TAG=$(jq -er '.tag_name | select(type=="string" and length>0)' <<< "$json") || return 1
  arch=$(lean_arch "$kind") || return 1
  if [[ "$kind" == xray ]]; then name="Xray-linux-$arch.zip"; else name="hysteria-linux-$arch"; fi
  LEAN_ASSET_NAME="$name"
  LEAN_ASSET_URL=$(jq -er --arg n "$name" \
    '[.assets[] | select(.name==$n) | .browser_download_url][0] | select(type=="string")' <<< "$json") || {
    die "$kind $LEAN_TAG has no asset named $name for this architecture"; return 1
  }
  LEAN_SHA=''
  if [[ "$kind" == xray ]]; then
    # Xray publishes "<asset>.dgst" containing "SHA2-256= <hex>".
    local dg lines
    dg=$(curl -fsSL --connect-timeout 10 -m 30 "$LEAN_ASSET_URL.dgst" 2>/dev/null) || dg=''
    lines=$(sed -n 's/^SHA2-256=[[:space:]]*\([0-9a-fA-F]\{64\}\)$/\1/p' <<< "$dg") || lines=''
    LEAN_SHA=${lines%%$'\n'*}
  else
    LEAN_SHA=$(jq -er --arg n "$name" \
      '[.assets[] | select(.name==$n) | .digest
        | select(type=="string" and test("^sha256:[0-9a-f]{64}$"))][0] | ltrimstr("sha256:")' <<< "$json") || LEAN_SHA=''
  fi
}

lean_fetch_verified() {
  # $1 url, $2 expected sha256, $3 output path.
  # Streams through a fifo so the payload is hashed without ever being stored
  # twice, and writes it out in flushed 1 MB steps for the small cgroup.
  local url="$1" want="$2" out="$3"
  local fifo="$LEAN_STAGE_DIR/fetch.fifo" got='' pid='' rc=1
  rm -f -- "$fifo" "$LEAN_STAGE_DIR/fetch.out" "$out" || return 1
  mkfifo -m 600 "$fifo" || return 1
  : > "$out" || return 1
  (exec 8>&-; exec sha256sum < "$fifo" > "$LEAN_STAGE_DIR/fetch.out") & pid=$!
  if curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 \
       --connect-timeout 20 -m 1800 -o - "$url" 2>/dev/null |
     tee "$fifo" |
     write_bounded "$out"; then
    rc=0
  fi
  if (( rc != 0 )); then kill "$pid" 2>/dev/null || true; fi
  wait "$pid" 2>/dev/null || rc=1
  if [[ -r "$LEAN_STAGE_DIR/fetch.out" ]]; then
    read -r got _ < "$LEAN_STAGE_DIR/fetch.out" || got=''
  fi
  rm -f -- "$fifo" "$LEAN_STAGE_DIR/fetch.out"
  if [[ "$rc" != 0 ]]; then rm -f -- "$out"; return 1; fi
  if [[ -z "$want" ]]; then
    rm -f -- "$out"
    die "No published SHA-256 found for $url"
    return 1
  fi
  if [[ "${got,,}" != "${want,,}" ]]; then
    rm -f -- "$out"
    die "SHA-256 mismatch for $(basename -- "$url")"
    return 1
  fi
  return 0
}

lean_download() {
  # $1 kind, $2 stage dir. Prints ONLY the binary path on stdout: the caller
  # captures it with $(...), so every diagnostic here must go to stderr.
  local kind="$1" stage="$2" bin
  lean_resolve_release "$kind" >&2 || {
    die "Cannot determine the latest $kind release (network failure or GitHub API rate limit)"; return 1
  }
  _info2 "Downloading $kind $LEAN_TAG ($LEAN_ASSET_NAME)" >&2
  if [[ "$kind" == xray ]]; then
    local rc=0
    _cmd unzip || { install_packages unzip >&2 || { die 'unzip is required for the Xray release'; return 1; }; }
    lean_fetch_verified "$LEAN_ASSET_URL" "$LEAN_SHA" "$stage/$LEAN_ASSET_NAME" >&2 || return 1
    bin="$stage/xray"
    # Extract only the program itself; geoip/geosite data is unused here and
    # would cost another 10 MB of page cache on this machine.
    (set -o pipefail; unzip -p "$stage/$LEAN_ASSET_NAME" xray 2>/dev/null | write_bounded "$bin") || rc=$?
    if (( rc != 0 )); then die 'Cannot extract xray from the release zip'; return 1; fi
    rm -f -- "$stage/$LEAN_ASSET_NAME" || return 1
  else
    bin="$stage/$LEAN_ASSET_NAME"
    lean_fetch_verified "$LEAN_ASSET_URL" "$LEAN_SHA" "$bin" >&2 || return 1
  fi
  chmod 755 "$bin" || return 1
  printf '%s\n' "$bin"
}

stage_lean_cores() {
  # Stage only the standalone core for this run's protocol.
  local stage_root stage bin bytes
  stage_root=$(core_stage_root) || return 1
  mkdir -p "$stage_root" || return 1
  LEAN_STAGE_DIR=$(mktemp -d "$stage_root/lean-install.XXXXXX") || return 1
  lowmem_cgroup_guard || return 1
  stage="$LEAN_STAGE_DIR"
  if [[ "$MODE" == reality ]]; then
    bin=$(lean_download xray "$stage") || return 1
    "$bin" version >/dev/null 2>&1 || { die 'Downloaded Xray binary does not run on this machine'; return 1; }
    bytes=$(stat -c %s "$bin" 2>/dev/null) || return 1
    LEAN_XRAY="$bin"
    _ok2 "Xray staged ($bytes bytes)." || return 1
  fi
  if [[ "$MODE" == hy2 ]]; then
    bin=$(lean_download hysteria "$stage") || return 1
    "$bin" version >/dev/null 2>&1 || { die 'Downloaded Hysteria binary does not run on this machine'; return 1; }
    bytes=$(stat -c %s "$bin" 2>/dev/null) || return 1
    LEAN_HYSTERIA="$bin"
    _ok2 "Hysteria staged ($bytes bytes)." || return 1
  fi
}

lean_xray_credentials() {
  # Xray has labeled the public key PublicKey, Password, and Password (PublicKey).
  local out first
  out=$("$LEAN_XRAY" x25519 2>/dev/null) || { die 'xray x25519 failed'; return 1; }
  # Read the first matching line without a head pipeline (which can SIGPIPE).
  first=$(sed -En 's/^[[:space:]]*[Pp]rivate[[:space:]]*[Kk]ey[[:space:]]*:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' <<< "$out") || return 1
  PRIVATE_KEY=${first%%$'\n'*}
  first=$(sed -En 's/^[[:space:]]*([Pp]assword([[:space:]]+\([Pp]ublic[[:space:]]*[Kk]ey\))?|[Pp]ublic[[:space:]]*[Kk]ey)[[:space:]]*:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\3/p' <<< "$out") || return 1
  PUBLIC_KEY=${first%%$'\n'*}
  [[ -n "$PRIVATE_KEY" && -n "$PUBLIC_KEY" ]] || { die 'Cannot parse the Xray Reality keypair'; return 1; }
  UUID=$("$LEAN_XRAY" uuid 2>/dev/null) || { die 'xray uuid failed'; return 1; }
  [[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || { die 'Xray returned a malformed UUID'; return 1; }
  # Reality short ids are 0-16 hex characters, even length; 8 keeps it short.
  SHORT_ID=$(set -o pipefail; od -An -tx1 -N4 /dev/urandom | tr -d ' \n') || { die 'Cannot generate a Reality short id'; return 1; }
  [[ "$SHORT_ID" =~ ^[0-9a-f]{8}$ ]] || { die 'Cannot generate a Reality short id'; return 1; }
}

lean_xray_config() {
  # $1 = output path. One VLESS Reality inbound, validated by `xray run -test`.
  local out="$1" dest="$REALITY_DEST_HOST" log_level=warning
  if [[ "${LOG_FILE_DISABLED:-0}" == 1 || "${LOW_MEMORY:-0}" == 1 ]]; then log_level=none; fi
  [[ "$dest" != *:* ]] || dest="[$dest]"
  jq -n \
    --arg log_level "$log_level" \
    --arg listen "$LISTEN_ADDR" \
    --argjson port "$ACTUAL_LISTEN_PORT" \
    --arg uuid "$UUID" \
    --arg sni "$REALITY_SERVER_NAME" \
    --arg dest "$dest" \
    --argjson dport "$REALITY_DEST_PORT" \
    --arg key "$PRIVATE_KEY" \
    --arg sid "$SHORT_ID" \
    '{
      log: {logLevel: $log_level},
      inbounds: [{
        listen: $listen,
        port: $port,
        protocol: "vless",
        settings: {
          decryption: "none",
          clients: [{id: $uuid, flow: "xtls-rprx-vision"}]
        },
        streamSettings: {
          network: "tcp",
          security: "reality",
          realitySettings: {
            show: false,
            dest: ($dest + ":" + ($dport|tostring)),
            serverNames: [$sni],
            privateKey: $key,
            shortIds: [$sid]
          }
        },
        sniffing: {enabled: true, routeOnly: true, destOverride: ["http", "tls", "quic"]}
      }],
      outbounds: [{protocol: "freedom", tag: "direct"}, {protocol: "blackhole", tag: "block"}],
      routing: {
        domainStrategy: "AsIs",
        rules: [{type: "field", ip: ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"], outboundTag: "block"}]
      }
    }' > "$out" || return 1
  chmod 600 "$out" || return 1
  local status=0
  "$LEAN_XRAY" run -test -c "$out" >/dev/null 2>&1 || status=$?
  [[ "$status" == 0 ]] || { die "Xray configuration preflight failed (exit $status); the live binary and configuration were not replaced"; return 1; }
}

lean_hysteria_config() {
  # $1 = output path, $2 = token file. Hysteria obtains its own certificate
  # through ACME with the Cloudflare DNS-01 challenge, so no openssl is needed,
  # and QUIC windows are squeezed for a small cgroup.
  local out="$1" token_file="$2" listen_addr token masq
  [[ -s "$token_file" ]] || { die "Cloudflare token missing: $token_file"; return 1; }
  token=$(sed -n 's/^dns_cloudflare_api_token[[:space:]]*=[[:space:]]*//p' "$token_file" 2>/dev/null) || return 1
  token=${token%%$'\n'*}
  [[ -n "$token" ]] || { die "Cloudflare token missing in $token_file"; return 1; }
  case "$LISTEN_ADDR" in
    0.0.0.0|'') listen_addr=":$HY2_LISTEN_PORT" ;;
    *:*)        listen_addr="[$LISTEN_ADDR]:$HY2_LISTEN_PORT" ;;
    *)          listen_addr="$LISTEN_ADDR:$HY2_LISTEN_PORT" ;;
  esac
  masq="$HY2_MASQUERADE_HTML"
  jq -n \
    --arg listen "$listen_addr" \
    --arg auth "$HY2_PASSWORD" \
    --arg obfs "$HY2_OBFS" \
    --arg obfs_pw "$HY2_OBFS_PASSWORD" \
    --arg sni "$HY2_SNI" \
    --arg email "$ACME_EMAIL" \
    --arg masq "$masq" \
    --arg token "$token" \
    --arg acme_dir "$CONFIG_DIR/acme" \
    '{
      listen: $listen,
      auth: {type: "password", password: $auth},
      acme: {
        domains: [$sni],
        email: $email,
        ca: "letsencrypt",
        type: "dns",
        dir: $acme_dir,
        dns: {name: "cloudflare", config: {cloudflare_api_token: $token}}
      },
      quic: {
        initStreamReceiveWindow: 1048576,
        maxStreamReceiveWindow: 2097152,
        initConnReceiveWindow: 3145728,
        maxConnReceiveWindow: 8388608,
        maxIdleTimeout: "30s",
        maxIncomingStreams: 256,
        disablePathMTUDiscovery: true
      },
      ignoreClientBandwidth: true,
      masquerade: {
        type: "string",
        string: {content: $masq, headers: {"content-type": "text/html; charset=utf-8"}, statusCode: 200}
      }
    }
    + (if $obfs == "none" then {}
       elif $obfs == "gecko" then {obfs: {type: "gecko", gecko: {password: $obfs_pw}}}
       else {obfs: {type: "salamander", salamander: {password: $obfs_pw}}}
       end)' > "$out" || return 1
  chmod 600 "$out" || return 1
}

lean_client_outbounds() {
  # Build the sing-box client array for the lean servers. The mobile profile
  # is protocol-level, so it is identical to what the sing-box server produces.
  if [[ "$MODE" == reality ]]; then
    CLIENT_OUTBOUNDS=$(jq -cn --arg ip "$SERVER_IP" --argjson port "$LISTEN_PORT" --arg uuid "$UUID" \
      --arg sni "$REALITY_SERVER_NAME" --arg key "$PUBLIC_KEY" --arg sid "$SHORT_ID" '
      [{type:"vless",tag:"reality-out",server:$ip,server_port:$port,uuid:$uuid,
        flow:"xtls-rprx-vision",
        tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:"chrome"},
             reality:{enabled:true,public_key:$key,short_id:$sid}}}]') || return 1
  elif [[ "$MODE" == hy2 ]]; then
    CLIENT_OUTBOUNDS=$(jq -cn --arg ip "$SERVER_IP" --argjson ports "$HY2_PORTS_JSON" \
      --argjson count "$HY2_PORT_COUNT" --argjson single "$HY2_SINGLE_PORT" \
      --arg hop "$HY2_HOP_INTERVAL" --arg pw "$HY2_PASSWORD" \
      --arg obfs "$HY2_OBFS" --arg opw "$HY2_OBFS_PASSWORD" --arg sni "$HY2_SNI" '
      [{type:"hysteria2",tag:"hy2-out",server:$ip,password:$pw,
        tls:{enabled:true,server_name:$sni,alpn:["h3"]}}
       + (if $count==1 then {server_port:$single}
          else {server_ports:$ports,hop_interval:$hop} end)
       + (if $obfs=="none" then {} else {obfs:{type:$obfs,password:$opw}} end)]') || return 1
  else
    validate_install_mode "$MODE"; return 1
  fi
}

lean_client_configs() {
  # $1 = output dir; writes the same file set as the sing-box path.
  local dir="$1"
  mkdir -p "$dir" || return 1
  lean_client_outbounds || return 1
  write_client_profiles "$dir" || return 1
  chmod 600 "$dir"/*.json || return 1
}

lean_place_binary() {
  # $1 staged path, $2 destination. Rename when possible: copying a 34 MB
  # binary again would repeat the write burst this machine cannot absorb.
  local src="$1" dst="$2" tmp
  mkdir -p "${dst%/*}" || return 1
  # Register the old binary for rollback without copying it when possible.
  backup_install_path "$dst" link || return 1
  if [[ "$(stat -c %d "${src%/*}" 2>/dev/null)" == "$(stat -c %d "${dst%/*}" 2>/dev/null)" ]]; then
    chmod 755 "$src" || return 1
    mv -fT -- "$src" "$dst" || return 1
  else
    tmp=$(mktemp "${dst%/*}/.lean.XXXXXX") || return 1
    if ! install -m 755 "$src" "$tmp" || ! mv -fT -- "$tmp" "$dst"; then
      rm -f -- "$tmp"; return 1
    fi
  fi
}

canonical_path_for_policy() {
  # Resolve symlinks, including paths whose final directories do not exist yet.
  local path="$1" suffix='' resolved part
  local -a parts=() normalized=()
  [[ "$path" == /* ]] || path="$PWD/$path"
  if resolved=$(readlink -m -- "$path" 2>/dev/null); then printf '%s\n' "$resolved"; return 0; fi
  while [[ ! -e "$path" && ! -L "$path" && "$path" != / ]]; do
    suffix="/${path##*/}$suffix"; path="${path%/*}"; [[ -n "$path" ]] || path=/
  done
  resolved=$(readlink -f -- "$path" 2>/dev/null) || return 1
  IFS=/ read -r -a parts <<< "$resolved$suffix"
  for part in "${parts[@]}"; do
    case "$part" in
      ''|.) ;;
      ..) if (( ${#normalized[@]} )); then unset 'normalized[${#normalized[@]}-1]'; fi ;;
      *) normalized+=("$part") ;;
    esac
  done
  (IFS=/; printf '/%s\n' "${normalized[*]}")
}

filesystem_type_for_path() {
  # /proc mount tables escape whitespace. Match the longest *component* prefix;
  # / must match descendants too, and later stacked mounts take precedence.
  local path table format
  path=$(canonical_path_for_policy "$1") || return 1
  if [[ -r /proc/self/mountinfo ]]; then table=/proc/self/mountinfo; format=info
  elif [[ -r /proc/mounts ]]; then table=/proc/mounts; format=mounts
  else return 1; fi
  awk -v path="$path" -v format="$format" '
    function decode(s, out,i,t) {
      out="";
      for(i=1;i<=length(s);i++) {
        t=substr(s,i,4);
        if(t=="\\040") {out=out " ";i+=3}
        else if(t=="\\011") {out=out sprintf("%c",9);i+=3}
        else if(t=="\\012") {out=out sprintf("%c",10);i+=3}
        else if(t=="\\134") {out=out sprintf("%c",92);i+=3}
        else out=out substr(s,i,1)
      }
      return out
    }
    { if(format=="info") {
        mount=decode($5); fs="";
        for(i=7;i<=NF;i++) if($i=="-") {fs=$(i+1);break}
      } else {mount=decode($2);fs=$3}
      if(fs!="" && (mount=="/" || path==mount || index(path,mount "/")==1) && length(mount)>=best) {
        best=length(mount); found=fs
      }
    }
    END {if(found=="") exit 1; print found}
  ' "$table"
}

configure_logging_policy() {
  # Call after LOW_MEMORY is decided, before either installation branch.
  local fs
  fs=$(filesystem_type_for_path /var/log 2>/dev/null) || fs=unknown
  if [[ "${LOW_MEMORY:-0}" == 1 || "${LOG_FILE_DISABLED:-0}" == 1 ]]; then
    LOG_FILE_DISABLED=1
  else
    case "$fs" in
      tmpfs|ramfs|rootfs) LOG_FILE_DISABLED=1 ;;
      unknown) LOG_FILE_DISABLED=1; _warn2 '无法确认 /var/log 文件系统，保守禁用默认文件日志。' ;;
      *) LOG_FILE_DISABLED=0 ;;
    esac
  fi
  SERVICE_LOG_DISABLED="$LOG_FILE_DISABLED"
  LOGROTATE_NEEDED=0
  if [[ "$LOG_FILE_DISABLED" != 1 ]]; then LOGROTATE_NEEDED=1; fi
  # Existing custom disk logs survive the policy and still need rotation.
  if [[ -f "${CONFIG_FILE:-/etc/sing-box/config.json}" ]]; then
    local existing_output
    existing_output=$(jq -r 'if .log.disabled == true then empty else (.log.output // empty) end' "${CONFIG_FILE:-/etc/sing-box/config.json}" 2>/dev/null) || existing_output=''
    if [[ -n "$existing_output" ]] && log_path_is_disk_backed "$existing_output"; then
      if [[ "$LOG_FILE_DISABLED" != 1 ]] || ! jq -e '.log == {level:"warn",output:"/var/log/sing-box.log",timestamp:true}' "${CONFIG_FILE:-/etc/sing-box/config.json}" >/dev/null; then LOGROTATE_NEEDED=1; fi
    fi
  fi
  # A protocol not selected this run may still have disk-backed OpenRC logs.
  local script line path
  for script in /etc/init.d/xray /etc/init.d/hysteria; do
    [[ -r "$script" ]] || continue
    while IFS= read -r line; do
      case "$line" in output_log=*)
        path="${line#output_log=}"; path="${path#\"}"; path="${path%\"}"
        if log_path_is_disk_backed "$path"; then LOGROTATE_NEEDED=1; fi ;;
      esac
    done < "$script"
  done
  if [[ "$LOG_FILE_DISABLED" == 1 ]]; then
    _info2 '默认文件日志和服务 stdout/stderr 已禁用；不会删除历史日志或覆盖自定义日志路径。'
  fi
}

apply_singbox_log_policy() {
  # Only mutate the staged candidate, never the live config or historical logs.
  local file="$1" output tmp
  [[ "${LOG_FILE_DISABLED:-0}" == 1 || "${LOW_MEMORY:-0}" == 1 ]] || return 0
  output=$(jq -r '.log.output // empty' "$file") || return 1
  if ! jq -e '(.log == null) or (.log == {level:"warn",output:"/var/log/sing-box.log",timestamp:true}) or (.log.disabled == true and (.log | has("output") | not))' "$file" >/dev/null; then
    _warn2 "保留自定义 sing-box log 配置（输出 ${output:-stdout/stderr}）；低内存/禁用日志策略不会覆盖自定义级别或路径，请自行限制日志大小。"
    return 0
  fi
  tmp=$(mktemp "${file%/*}/.log-policy.XXXXXX") || return 1
  if ! jq '.log = ((.log // {}) + {disabled:true} | del(.output))' "$file" > "$tmp" ||
     ! chmod 600 "$tmp" || ! mv -fT -- "$tmp" "$file"; then
    rm -f -- "$tmp"; return 1
  fi
}

lean_service_write() {
  # $1 name, $2 bin, $3 description, $4.. = command arguments.
  local name="$1" bin="$2" desc="$3" args tmp service_log='' log_path="/var/log/$1.log"
  shift 3
  args="$*"
  if [[ "${SERVICE_LOG_DISABLED:-${LOG_FILE_DISABLED:-0}}" == 1 || "${LOW_MEMORY:-0}" == 1 ]]; then
    service_log=$'StandardOutput=null\nStandardError=null'
    log_path=/dev/null
  fi
  if [[ "${INSTALL_INIT:-}" == systemd ]]; then
    tmp="/etc/systemd/system/$name.service"
    mkdir -p /etc/systemd/system || return 1
    backup_install_path "$tmp" || return 1
    cat > "$tmp" <<EOF || return 1
[Unit]
Description=$desc
After=network.target
[Service]
$LEAN_GO_ENV
$service_log
ExecStart=$bin $args
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || return 1
    enable_install_service "$name" || return 1
  else
    tmp="/etc/init.d/$name"
    mkdir -p /etc/init.d || return 1
    backup_install_path "$tmp" || return 1
    cat > "$tmp" <<EOF || return 1
#!/sbin/openrc-run
name="$name"
description="$desc"
$LEAN_GO_RC
command="$bin"
command_args="$args"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/\${RC_SVCNAME}.supervisor.pid"
output_log="$log_path"
error_log="$log_path"
# `use`, not `need`: minimal containers may have no net service at all.
depend() { use net; }
EOF
    chmod 755 "$tmp" || return 1
    enable_install_service "$name" || return 1
  fi
}

lean_service_start() {
  # $1 name; starts and confirms the service is running.
  local name="$1"
  INSTALL_STARTED+=("$name")
  change_service_state restart "$name" || return 1
  [[ "${INSTALL_INIT:-}" != systemd ]] || sleep 2
  service_is_running "$name"
}

core_service_config() {
  case "$1" in
    sing-box) printf '%s\n' "${CONFIG_FILE:-/etc/sing-box/config.json}" ;;
    xray) printf '%s/xray.json\n' "${CONFIG_DIR:-/etc/sing-box}" ;;
    hysteria) printf '%s/hysteria.yaml\n' "${CONFIG_DIR:-/etc/sing-box}" ;;
    *) return 1 ;;
  esac
}

core_pid_matches() {
  # Require the real executable and an exact config argument, not pgrep substrings.
  local pid="$1" bin="$2" config="$3" exe expected arg candidate='' command_ok=0 i
  local -a argv=()
  [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/$pid/cmdline" ]] || return 1
  expected=$(readlink -f -- "$bin" 2>/dev/null) || return 1
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || return 1
  # Linux keeps the old executable mapped after an atomic binary replacement.
  exe=${exe% (deleted)}
  [[ "$exe" == "$expected" ]] || return 1
  while IFS= read -r -d '' arg; do argv+=("$arg"); done < "/proc/$pid/cmdline"
  for ((i=1; i<${#argv[@]}; i++)); do
    arg="${argv[i]}"
    case "$arg" in run|server) command_ok=1 ;; esac
    case "$arg" in
      -c|--config|-config) candidate="${argv[i+1]:-}" ;;
      --config=*|-config=*) candidate="${arg#*=}" ;;
      *) continue ;;
    esac
    if [[ "$candidate" != /* ]]; then
      candidate="$(readlink -f "/proc/$pid/cwd" 2>/dev/null)/$candidate"
    fi
    candidate=$(canonical_path_for_policy "$candidate") || return 1
    [[ "$candidate" == "$config" ]] || return 1
  done
  # A missing config must not identify an unrelated temporary client/core.
  [[ "$command_ok" == 1 && -n "$candidate" && "$candidate" == "$config" ]]
}

core_application_pid() {
  # $4=service requires an init-associated PID; global fallback is health-only.
  # Never emit a supervisor PID; ambiguous applications fail closed.
  local name="$1" bin="${2:-/usr/local/bin/$1}" config pid='' file proc parent key value exe arg supervisor_ok
  local scope="${4:-health}"
  local -a matches=()
  config="${3:-$(core_service_config "$name")}" || return 1
  config=$(canonical_path_for_policy "$config") || return 1
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then
    pid=$(systemctl show --property=MainPID --value "$name.service" 2>/dev/null) || pid=''
    if core_pid_matches "$pid" "$bin" "$config"; then printf '%s\n' "$pid"; return 0; fi
  fi
  for file in "/run/$name.supervisor.pid" "/run/$name.pid"; do
    pid=''
    if [[ -r "$file" ]]; then read -r pid < "$file" || pid=''; fi
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    if core_pid_matches "$pid" "$bin" "$config"; then printf '%s\n' "$pid"; return 0; fi
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null) || continue
    [[ "${exe##*/}" == supervise-daemon ]] || continue
    supervisor_ok=0
    while IFS= read -r -d '' arg; do [[ "$arg" != "$name" ]] || supervisor_ok=1; done < "/proc/$pid/cmdline"
    [[ "$supervisor_ok" == 1 ]] || continue
    matches=()
    for proc in /proc/[0-9]*; do
      core_pid_matches "${proc##*/}" "$bin" "$config" || continue
      parent=''
      while read -r key value; do [[ "$key" != PPid: ]] || { parent="$value"; break; }; done < "$proc/status"
      [[ "$parent" != "$pid" ]] || matches+=("${proc##*/}")
    done
    if (( ${#matches[@]} == 1 )); then printf '%s\n' "${matches[0]}"; return 0; fi
    if (( ${#matches[@]} > 1 )); then return 1; fi
  done
  [[ "$scope" != service ]] || return 1
  matches=()
  for proc in /proc/[0-9]*; do
    if core_pid_matches "${proc##*/}" "$bin" "$config"; then matches+=("${proc##*/}"); fi
    if (( ${#matches[@]} > 1 )); then return 1; fi
  done
  (( ${#matches[@]} == 1 )) || return 1
  printf '%s\n' "${matches[0]}"
}

core_service_definition_owned() {
  # A matching loose process is not enough to authorize stopping a service.
  local name="$1" bin="$2" config="$3" definition line exec='' args=''
  if [[ "${INSTALL_INIT:-}" == systemd ]] || { _cmd systemctl && [[ -d /run/systemd/system ]]; }; then
    definition=$(systemctl show --property=ExecStart --value "$name.service" 2>/dev/null) || return 1
    [[ "$definition" == *"path=$bin ;"* && "$definition" == *"$config"* ]] || return 1
    core_pid_matches "$(systemctl show --property=MainPID --value "$name.service" 2>/dev/null)" "$bin" "$(canonical_path_for_policy "$config")"
  else
    [[ -r "/etc/init.d/$name" ]] || return 1
    while IFS= read -r line; do
      case "$line" in command=*) exec="${line#command=}" ;; command_args=*) args="${line#command_args=}" ;; esac
    done < "/etc/init.d/$name"
    [[ "$exec" == "\"$bin\"" || "$exec" == "'$bin'" || "$exec" == "$bin" ]] || return 1
    # Accept only the literal templates we generate, never source an init file.
    # Substring matching would also accept config.json.other and is not ownership.
    case "$name" in
      sing-box) [[ "$args" == "\"run -c $config\"" ]] || return 1 ;;
      xray) [[ "$args" == "\"run -c $config\"" ]] || return 1 ;;
      hysteria) [[ "$args" == "\"server -c $config --disable-update-check\"" ]] || return 1 ;;
      *) return 1 ;;
    esac
    # Require active OpenRC state, so a stray matching process cannot cause us
    # to stop or disable a different/inactive service merely sharing its name.
    rc-service "$name" status >/dev/null 2>&1
  fi
}

core_owned_by_us() {
  local name="$1" bin="/usr/local/bin/$1" config
  # BIN may already refer to a staged download; ownership always concerns the live path.
  config=$(core_service_config "$name") || return 1
  core_service_definition_owned "$name" "$bin" "$config" || return 1
  core_application_pid "$name" "$bin" "$config" service >/dev/null
}

stop_conflicting_cores() {
  # $@ = service names to keep. Switching cores otherwise leaves the previous
  # process holding the same port, which surfaces as a confusing bind error.
  local name keep
  for name in sing-box xray hysteria; do
    for keep in "$@"; do
      if [[ "$keep" == "$name" ]]; then continue 2; fi
    done
    if core_was_paused "$name" || core_owned_by_us "$name"; then
      if [[ "$name" == sing-box && "${CORE_IMPL:-singbox}" == lean ]]; then
        local selected_type=vless
        [[ "$MODE" != hy2 ]] || selected_type=hysteria2
        if ! jq -e --arg kind "$selected_type" '
          (.inbounds | type == "array") and
          all(.inbounds[]; .type == $kind)
        ' "$CONFIG_FILE" >/dev/null; then
          die '切换独立核心会停止 sing-box 中未选择的入站；请先迁移其他入站，本次未停止服务。'
          return 1
        fi
      fi
      _info2 "检测到本脚本上次安装的 $name 正在运行，先停止它以避免端口冲突。"
      # Record the previous state first, so a failed run can bring it back.
      local link
      snapshot_service "$name" || return 1
      if [[ "$INSTALL_INIT" == systemd ]]; then
        link="/etc/systemd/system/multi-user.target.wants/$name.service"
      else
        link="/etc/runlevels/default/$name"
      fi
      if [[ -e "$link" || -L "$link" ]]; then backup_install_path "$link" || return 1; fi
      if ! core_was_paused "$name"; then change_service_state stop "$name" || return 1; fi
      # Only remove the autostart link backed up above.
      if [[ -e "$link" || -L "$link" ]]; then rm -f -- "$link" || return 1; fi
    fi
  done
  return 0
}

lean_install_and_start() {
  # Install the selected standalone core, write its config, and start its service.
  local cfg="$CONFIG_DIR"
  LEAN_GO_ENV=''; LEAN_GO_RC=''
  if [[ -n "${GOMEMLIMIT:-}" ]]; then
    LEAN_GO_ENV="Environment=GOMEMLIMIT=$GOMEMLIMIT GOGC=${GOGC:-40}"
    LEAN_GO_RC="export GOMEMLIMIT=$GOMEMLIMIT GOGC=${GOGC:-40}"
  fi
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then INSTALL_INIT=systemd
  else
    # Same fallback as the sing-box path: a minimal Alpine container may have
    # no init package at all.
    if _cmd apk && ! _cmd rc-service; then install_packages openrc || true; fi
    _cmd rc-service && _cmd rc-update || { die 'Lean cores need systemd or OpenRC'; return 1; }
    INSTALL_INIT=openrc
  fi
  # Xray serves TCP and Hysteria serves UDP, so the two lean cores never
  # contend with each other. Both stay: re-running to refresh one protocol must
  # not take the other node offline. Only sing-box is displaced here.
  stop_conflicting_cores xray hysteria || return 1
  check_and_open_firewall || return 1
  if [[ "$MODE" == reality ]]; then
    snapshot_service xray || return 1
    lean_place_binary "$LEAN_XRAY" /usr/local/bin/xray || return 1
    backup_install_path "$cfg/xray.json" || return 1
    mv -fT -- "$WORK_DIR/xray.json" "$cfg/xray.json" || return 1
    lean_service_write xray /usr/local/bin/xray "Xray VLESS Reality" run -c "$cfg/xray.json" || return 1
  fi
  if [[ "$MODE" == hy2 ]]; then
    snapshot_service hysteria || return 1
    lean_place_binary "$LEAN_HYSTERIA" /usr/local/bin/hysteria || return 1
    # Hysteria stores its ACME account and certificates here; create it with
    # root-only permissions rather than letting the binary pick a default.
    mkdir -p "$cfg/acme" && chmod 700 "$cfg/acme" || return 1
    backup_install_path "$cfg/hysteria.yaml" || return 1
    mv -fT -- "$WORK_DIR/hysteria.yaml" "$cfg/hysteria.yaml" || return 1
    lean_service_write hysteria /usr/local/bin/hysteria "Hysteria 2 server" server -c "$cfg/hysteria.yaml" --disable-update-check || return 1
  fi
  if [[ "$MODE" == reality ]]; then
    lean_service_start xray || { failed_lean='xray'; return 1; }
  fi
  if [[ "$MODE" == hy2 ]]; then
    lean_service_start hysteria || { failed_lean='hysteria'; return 1; }
  fi
  return 0
}

lean_install_run() {
  # End-to-end lean path, mirroring the sing-box main sequence.
  local cfg="$CONFIG_DIR"
  stage_lean_cores || return 1
  if [[ "$MODE" == reality ]]; then
    lean_xray_credentials || return 1
  fi
  if [[ "$MODE" == hy2 ]]; then
    HY2_PASSWORD="${HY2_PASSWORD:-$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')}"
    HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')}"
    [[ -n "$HY2_PASSWORD" && -n "$HY2_OBFS_PASSWORD" ]] || { die 'Cannot generate HY2 credentials'; return 1; }
  fi
  [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]] || { die 'Installer transaction is not initialized'; return 1; }
  if [[ "$MODE" == reality ]]; then
    lean_xray_config "$WORK_DIR/xray.json" || return 1
    _ok2 'Xray 配置预检通过'
  else
    lean_hysteria_config "$WORK_DIR/hysteria.yaml" /root/.secrets/cloudflare.ini || return 1
  fi
  lean_client_configs "$WORK_DIR/outputs" || return 1
  render_node_output > "$WORK_DIR/outputs/node_output.txt" || return 1
  chmod 600 "$WORK_DIR/outputs/node_output.txt" || return 1
  _ok2 "已为 CORE_IMPL=lean 准备客户端配置"
  stage_output_publication || { die 'Could not stage client files'; return 1; }
  if ! lean_install_and_start; then
    if [[ -n "${failed_lean:-}" ]]; then
      die "$failed_lean failed to start; check its service log. Rolling back."
    else
      die 'Could not install the standalone core or its service. Rolling back.'
    fi
    return 1
  fi
  publish_outputs || { die 'Could not publish client files'; return 1; }
  CONFIG_ACCEPTED=1
  cat "$cfg/node_output.txt"
  # shownode reads a sing-box config, which the lean path does not write, so it
  # is always the plain printer here rather than the python3 version.
  # The config path has no spaces, so %s is enough and avoids busybox printf.
  if { printf '#!/bin/sh\nexec cat %s\n' "$cfg/node_output.txt" > /usr/local/bin/shownode; } 2>/dev/null &&
     chmod 700 /usr/local/bin/shownode; then
    _info2 "shownode 直接输出安装时的节点信息（$cfg/node_output.txt）。"
  else
    _warn2 "节点信息见 $cfg/node_output.txt"
  fi
  setup_logrotate || _warn2 'logrotate 未配置，日志不会自动切割。'
  if [[ "${SKIP_SSH_SETUP:-0}" != 1 ]]; then
    setup_ssh_key || _warn2 '节点已安装，但 SSH 密钥辅助设置失败。'
    enable_pubkey_auth || _warn2 'SSH 公钥登录未自动启用'
    setup_alias || _warn2 '节点已安装，但辅助命令设置失败。'
  fi
  _ok2 "安装完成：MODE=$MODE CORE_IMPL=lean. Read $cfg/node_output.txt"
}

