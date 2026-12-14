# Module: 40_outputs.sh — Client profile JSON/URI rendering, publication & shownode staging
# Reads: MODE, CORE_IMPL, WORK_DIR, CONFIG_DIR, CONFIG_FILE, BIN, SERVER_IP, NODE_NAME, LISTEN_PORT, PUBLIC_KEY, SHORT_ID, REALITY_SERVER_NAME, CLIENT_OUTBOUNDS, HY2_*, SELF_CHECK
# Writes: OUTPUTS_PUBLISHING (plus staged output files under WORK_DIR and CONFIG_DIR)
# Provides: full_client_config, write_client_profiles, prepare_outputs, uri_escape, render_outbound_snippets, render_node_output, stage_output_publication, publish_outputs, rollback_outputs, stage_shownode, install_shownode

full_client_config() {
  # $1 = selected outbound array, $2 = destination. Same mobile TUN/DNS/route
  # layout as the known working profile. PROXY selects this run's node.
  jq -n --argjson nodes "$1" '
    ($nodes | map(.tag)) as $tags |
    {log:{level:"warn",timestamp:true},
     dns:{servers:[{type:"https",tag:"remote-dns",server:"1.1.1.1",server_port:443,path:"/dns-query",detour:"PROXY"}],final:"remote-dns",strategy:"ipv4_only"},
     inbounds:[{type:"tun",tag:"tun-in",interface_name:"tun0",address:["172.19.0.1/30"],mtu:1400,auto_route:true,strict_route:true,stack:"system"}],
     outbounds:([{type:"selector",tag:"PROXY",outbounds:$tags,default:$tags[0]}]+$nodes),
     route:{rules:[{protocol:"dns",action:"hijack-dns"},{port:53,action:"hijack-dns"}],final:"PROXY",auto_detect_interface:true}}
  ' > "$2"
}

write_client_profiles() {
  local dir="$1"
  validate_install_mode "$MODE" || return 1
  printf '%s\n' "$CLIENT_OUTBOUNDS" | jq . > "$dir/client-outbounds.json" || return 1
  full_client_config "$CLIENT_OUTBOUNDS" "$dir/client.json" || return 1
  cp -- "$dir/client.json" "$dir/client-$MODE.json"
}

prepare_outputs() {
  local name
  mkdir -p "$WORK_DIR/outputs" || return 1
  write_client_profiles "$WORK_DIR/outputs" || return 1
  for name in "$WORK_DIR"/outputs/client.json "$WORK_DIR/outputs/client-$MODE.json"; do
    "$BIN" check -c "$name" || return 1
    chmod 600 "$name" || return 1
  done
  # client-outbounds.json is deliberately an array, not a runnable root config.
  jq -n --argjson nodes "$CLIENT_OUTBOUNDS" '{outbounds:$nodes}' > "$WORK_DIR/outbounds-check.json" || return 1
  "$BIN" check -c "$WORK_DIR/outbounds-check.json" || return 1
  chmod 600 "$WORK_DIR/outputs/client-outbounds.json" || return 1
  render_node_output > "$WORK_DIR/outputs/node_output.txt" || return 1
  chmod 600 "$WORK_DIR/outputs/node_output.txt"
}

uri_escape() { jq -rn --arg s "$1" '$s|@uri'; }

render_outbound_snippets() {
  jq --indent 2 '.[]' | sed 's/^/    /; s/^    }$/    },/'
}

render_node_output() {
  local host="$SERVER_IP" link name sni
  [[ "$host" != *:* ]] || host="[$host]"
  name=$(uri_escape "$NODE_NAME")
  printf 'Node: %s\nMode: %s\n' "$NODE_NAME" "$MODE"
  printf '%s\n' '重新运行行为：所选协议标签会被替换，其他入站配置保留。请为所选协议重新导入新的客户端配置'
  if [[ "$MODE" == reality ]]; then
    sni=$(uri_escape "$REALITY_SERVER_NAME")
    link="vless://$UUID@$host:$LISTEN_PORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$sni&fp=chrome&pbk=$PUBLIC_KEY&sid=$SHORT_ID&type=tcp#$name"
    printf '\nReality URI\n%s\n' "$link"
    printf '\nClash / Mihomo YAML 配置\n'
    # JSON quoted scalars are also valid YAML, including unusual node names.
    jq -r --arg name "$NODE_NAME" '.[]|select(.tag=="reality-out")| "- name: \($name|tojson)\n  type: vless\n  server: \(.server|tojson)\n  port: \(.server_port)\n  uuid: \(.uuid|tojson)\n  flow: xtls-rprx-vision\n  tls: true\n  servername: \(.tls.server_name|tojson)\n  client-fingerprint: chrome\n  reality-opts:\n    public-key: \(.tls.reality.public_key|tojson)\n    short-id: \(.tls.reality.short_id|tojson)\n    support-x25519mlkem768: true\n  network: tcp"' <<< "$CLIENT_OUTBOUNDS"
    # Values only, in outbound key order; boolean flags such as enabled are omitted.
    printf '\nReality 明文参数\n'
    jq -r '.[]|select(.tag=="reality-out")| .. | scalars | select(type!="boolean")' <<< "$CLIENT_OUTBOUNDS"
  fi
  if [[ "$MODE" == hy2 ]]; then
    printf '\nHY2 (%s): JSON is authoritative; no universal share URI is emitted.\n' "$HY2_OBFS"
    if [[ "$HY2_CERT_MODE" == le ]]; then
      printf "TLS SNI: %s; Let's Encrypt certificate, validated by the client's system roots.\\n" "$HY2_SNI"
    else
      printf 'TLS SNI: %s; inline certificate trust, no insecure bypass.\n' "$HY2_SNI"
    fi
    printf 'Single internal UDP listener: %s. Public UDP ports: %s.\n' "$HY2_LISTEN_PORT" "$HY2_SERVER_PORTS"
    if [[ ${HY2_PORT_HOPPING_MODE:-external} == local ]]; then
      printf 'Local inet UDP redirect enabled for the advertised ranges only, to UDP %s. Open the ENTIRE UDP range in cloud security groups; no cloud settings changed.\n' "$HY2_LISTEN_PORT"
    else
      printf 'External NAT mode: map EVERY public UDP port to this host UDP %s. No local NAT created.\n' "$HY2_LISTEN_PORT"
    fi
  fi
  printf '\nFull mobile profile for this run: %s/client.json\nProtocol profile: client-%s.json\nSelected outbound array: client-outbounds.json\n' "$CONFIG_DIR" "$MODE"
  printf '\n已选客户端出站配置片段（如果这是最后一个数组项，请删除末尾的逗号）\n'
  render_outbound_snippets <<< "$CLIENT_OUTBOUNDS"
  if [[ "$CORE_IMPL" == lean ]]; then
    printf '\n独立核心：协议握手和公网可达性未测试。请从客户端测试节点\n'
  elif [[ "${SELF_CHECK:-0}" == 1 ]]; then
    printf '\n自检验证本地协议握手和 HTTPS 出站，不验证公网 NAT 或 UDP 端口跳跃\n'
  else
    printf '\n已跳过协议自检（默认；SELF_CHECK=1 可启用）。请从客户端测试节点；安装程序从不验证公网 NAT 和 UDP 端口跳跃\n'
  fi
}

stage_output_publication() {
  local file name target
  mkdir -p "$WORK_DIR/publish" "$WORK_DIR/previous-outputs" || return 1
  # Back up only the files this run will replace, on the destination filesystem.
  for file in "$WORK_DIR"/outputs/*; do
    name=${file##*/}
    target="$CONFIG_DIR/$name"
    if [[ -e "$target" || -L "$target" ]]; then
      [[ -f "$target" || -L "$target" ]] || { die "Cannot replace client output: $target"; return 1; }
      cp -pP -- "$target" "$WORK_DIR/previous-outputs/$name" || return 1
    fi
    install -m 600 "$file" "$WORK_DIR/publish/$name" || return 1
  done
}

publish_outputs() {
  local file
  OUTPUTS_PUBLISHING=1
  for file in "$WORK_DIR"/publish/*; do
    mv -fT -- "$file" "$CONFIG_DIR/${file##*/}" || return 1
  done
}

rollback_outputs() {
  local file name backup failed=0
  for file in "$WORK_DIR"/outputs/*; do
    name=${file##*/}
    # A missing staged file means its rename completed, even if we got a signal.
    [[ ! -e "$WORK_DIR/publish/$name" ]] || continue
    backup="$WORK_DIR/previous-outputs/$name"
    if [[ -e "$backup" || -L "$backup" ]]; then
      mv -fT -- "$backup" "$CONFIG_DIR/$name" || failed=1
    else
      rm -f -- "$CONFIG_DIR/$name" || failed=1
    fi
  done
  return "$failed"
}

stage_shownode() {
  cat > "$WORK_DIR/shownode.py" <<'SHOWNODE_PY'
# @@EMBED:tools/shownode.py@@
SHOWNODE_PY
  {
    printf '#!/bin/bash\n'
    printf 'exec python3 -I /usr/local/libexec/vps-network-tools/shownode.py %q %q "$@"\n' "$CONFIG_DIR" "$CONFIG_FILE"
  } > "$WORK_DIR/shownode"
}

install_shownode() {
  python3 -I "$WORK_DIR/shownode.py" "$CONFIG_DIR" "$CONFIG_FILE" \
    --record-install "$WORK_DIR/outputs/client-outbounds.json" "$NODE_NAME" || return 1
  install -d -m 755 /usr/local/libexec/vps-network-tools /usr/local/bin &&
    install -m 700 "$WORK_DIR/shownode.py" /usr/local/libexec/vps-network-tools/shownode.py &&
    install -m 700 "$WORK_DIR/shownode" /usr/local/bin/shownode
}

