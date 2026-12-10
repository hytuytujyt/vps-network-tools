# Module: 55_hy2_hop.sh — HY2 local nftables port-hopping prepare, install & configure
# Reads: MODE, WORK_DIR, SERVER_IP, CONFIG_FILE, HY2_PORT_HOPPING_MODE, HY2_HOPPING_INTERFACE, HY2_INTERVALS_JSON, HY2_LISTEN_PORT
# Writes: HY2_HOP_ACTIVE, HY2_HOP_JSON, HY2_HOP_INIT, HY2_RC_DEP, INSTALL_HOP_SNAPSHOT
# Provides: hy2_hop_prepare, hy2_hop_install, hy2_hop_configure

# Local hopping uses nftables only; never changes host traffic queues.
hy2_hop_prepare() {
  HY2_HOP_ACTIVE=0
  # Old network state must be reviewed explicitly; never delete host queues.
  if [[ -e /etc/hy2-limit/state.json || -e /run/hy2-limit-live.json || -e /etc/systemd/system/sing-box.service.d/hy2-limit.conf ]]; then
    die 'Legacy networking integration detected; restore/review the previous installation before retrying. No host queues changed.'; return 1
  fi
  local state=/etc/hy2-hop/state.json
  HY2_RC_DEP=''
  if [[ "$MODE" == reality ]]; then
    if [[ -e "$state" ]]; then
      # This run leaves HY2 untouched; keep the existing boot integration.
      if [[ ! -x /usr/local/sbin/hy2-hop || ! -f "$CONFIG_FILE" ]] ||
         ! jq -e --arg config "$CONFIG_FILE" --slurpfile live "$CONFIG_FILE" '
           .port as $port | .config==$config and .hop.mode=="local" and
           any($live[0].inbounds[]?; .type=="hysteria2" and .listen_port==$port)
         ' "$state" >/dev/null; then
        die 'Existing HY2 forwarding does not match the live config; review it before installing another protocol'
        return 1
      fi
      HY2_RC_DEP=hy2-hop
    fi
    return 0
  fi
  if [[ -e "$state" ]]; then
    if [[ "$HY2_PORT_HOPPING_MODE" != local || ! -f "$CONFIG_FILE" ]] ||
       ! jq -e --arg config "$CONFIG_FILE" --slurpfile live "$CONFIG_FILE" '
         .port as $port | .config==$config and .hop.mode=="local" and
         any($live[0].inbounds[]?; .type=="hysteria2" and .tag=="hythy2" and .listen_port==$port)
       ' "$state" >/dev/null; then
      die 'Existing local forwarding must belong to hythy2 and remain local; review it before changing HY2'
      return 1
    fi
  fi
  [[ "$HY2_PORT_HOPPING_MODE" == local ]] || return 0
  _cmd nft || install_packages nftables
  _cmd ip || install_packages iproute2
  _cmd flock || install_packages util-linux
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then HY2_HOP_INIT=systemd
  elif _cmd rc-service && _cmd rc-update; then HY2_HOP_INIT=openrc
  else die 'Local hopping requires systemd or OpenRC'; return 1; fi
  HY2_HOP_ACTIVE=1
}

hy2_hop_install() {
  [[ "${HY2_HOP_ACTIVE:-0}" == 1 ]] || return 0
  cat > "$WORK_DIR/hy2-hop" <<'HY2_HOP_HELPER'
# @@EMBED:tools/hy2-hop.sh@@
HY2_HOP_HELPER
  local iface assume_public=0
  # Choosing local forwarding means this host owns SERVER_IP. If SERVER_IP is a public literal,
  # accept a default-route NIC that only has a private address (provider 1:1 NAT).
  if [[ "$SERVER_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    [[ "$SERVER_IP" =~ ^(0\.|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|22[4-9]\.|2[3-5][0-9]\.) ]] || assume_public=1
  elif [[ "$SERVER_IP" =~ ^[23][0-9a-fA-F]{0,3}: ]]; then assume_public=1; fi
  iface=$(HY2_ASSUME_PUBLIC=$assume_public bash "$WORK_DIR/hy2-hop" probe-interface "${HY2_HOPPING_INTERFACE:-}") || return 1
  HY2_HOP_JSON=$(jq -cn --arg i "$iface" --argjson p "$HY2_INTERVALS_JSON" '{mode:"local",ports:$p,iface:$i}') || return 1
  bash "$WORK_DIR/hy2-hop" snapshot > "$WORK_DIR/hy2-rules-before.json" || return 1
  backup_install_path /etc/hy2-hop/state.json && backup_install_path /etc/hy2-hop/nat.json || return 1
  INSTALL_HOP_SNAPSHOT=1
  mkdir -p /usr/local/sbin
  install_service_file "$WORK_DIR/hy2-hop" /usr/local/sbin/hy2-hop 700
  if [[ "$HY2_HOP_INIT" == systemd ]]; then
    mkdir -p /etc/systemd/system/sing-box.service.d
    cat > "$WORK_DIR/hy2-hop.service" <<'HOP_UNIT'
[Unit]
Description=HY2 local UDP forwarding
After=network-online.target
Wants=network-online.target
Before=sing-box.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/hy2-hop restore
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
HOP_UNIT
    cat > "$WORK_DIR/hy2-hop.conf" <<'HOP_DROP'
[Unit]
Requires=hy2-hop.service
After=hy2-hop.service
[Service]
ExecStartPre=/usr/local/sbin/hy2-hop restore
HOP_DROP
    install_service_file "$WORK_DIR/hy2-hop.service" /etc/systemd/system/hy2-hop.service 644 &&
      install_service_file "$WORK_DIR/hy2-hop.conf" /etc/systemd/system/sing-box.service.d/hy2-hop.conf 644 &&
      enable_install_service hy2-hop && systemctl daemon-reload || return 1
  else
    cat > "$WORK_DIR/hy2-hop.rc" <<'HOP_RC'
#!/sbin/openrc-run
name="hy2-hop"
depend() { use net; before sing-box; }
start() { /usr/local/sbin/hy2-hop restore; }
stop() { return 0; }
HOP_RC
    install_service_file "$WORK_DIR/hy2-hop.rc" /etc/init.d/hy2-hop 755 &&
      enable_install_service hy2-hop || return 1
    HY2_RC_DEP=hy2-hop
  fi
}

# Apply before service startup so its restore hooks see the candidate listener.
hy2_hop_configure() {
  [[ "${HY2_HOP_ACTIVE:-0}" == 1 ]] || return 0
  /usr/local/sbin/hy2-hop configure "$HY2_LISTEN_PORT" "$HY2_HOP_JSON" "$CONFIG_FILE"
}

