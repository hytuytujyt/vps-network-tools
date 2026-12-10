# Module: 60_node_switches.sh — Independent vless/hy2 nftables switches & boot restore hooks
# Reads: CONFIG_FILE, INSTALL_DEPENDENCIES_PREPARED
# Writes: /usr/local/bin/{vless,hy2}, /usr/local/libexec/vps-network-tools/node-switch*, systemd/OpenRC restore units
# Provides: install_node_switches

# Independent ingress switches; deliberately separate from the HY2 NAT table.
install_node_switches() (
  set -e
  umask 077
  local lib=/usr/local/libexec/vps-network-tools tmp cmd dst cap_eff
  [[ "$EUID" == 0 ]] || { die 'Run as root'; return 1; }
  # CAP_NET_ADMIN is bit 12, the low bit of the fourth hex digit from the right.
  cap_eff=$(awk '$1 == "CapEff:" { print $2; exit }' /proc/self/status 2>/dev/null) || cap_eff=''
  if [[ "$cap_eff" =~ ^[[:xdigit:]]*[02468aAcCeE][[:xdigit:]]{3}$ ]]; then
    _warn2 '跳过节点开关安装：当前环境缺少 CAP_NET_ADMIN，无法管理 nftables。'
    return 0
  fi
  if [[ ! -r "$CONFIG_FILE" ]]; then
    die "Cannot read server config: $CONFIG_FILE"
    return 1
  fi
  if ! _cmd python3; then
    _warn2 '跳过节点开关安装：缺少 python3。'
    return 0
  fi
  if [[ "${INSTALL_DEPENDENCIES_PREPARED:-0}" == 1 ]] && { ! _cmd ss || ! _cmd nft; }; then
    _warn2 '跳过节点开关：预装依赖不完整，不在核心运行后重试包管理器。'
    return 0
  fi
  if ! _cmd ss; then
    if _cmd apk; then install_packages iproute2-ss || return 1
    elif _cmd dnf || _cmd yum; then install_packages iproute || return 1
    else install_packages iproute2 || return 1; fi
  fi
  _cmd nft || install_packages nftables || return 1
  if ! _cmd python3 || ! _cmd nft || ! _cmd ss; then
    die 'Node switches require python3, nft and ss'
    return 1
  fi
  nft -j list ruleset >/dev/null || { die 'Node switches require permission to manage nftables (CAP_NET_ADMIN)'; return 1; }
  if ! { _cmd systemctl && [[ -d /run/systemd/system ]]; } && ! { _cmd rc-service && _cmd rc-update; }; then
    die 'Node switches require systemd or OpenRC for boot restore'; return 1
  fi
  for dst in /usr/local/bin/vless /usr/local/bin/hy2 "$lib/node-switch.py" "$lib/node-switch-restore" \
    /etc/systemd/system/sing-box.service.d/90-node-switch.conf /etc/init.d/sing-box-node-switch; do
    if [[ -L "$dst" ]] || { [[ -e "$dst" ]] && ! { [[ -f "$dst" ]] && grep -qxF '# vps-network-tools node-switch' "$dst"; }; }; then
      die "Will not overwrite existing file: $dst"; return 1
    fi
  done
  tmp=$(mktemp -d) || return 1
  trap 'rm -rf -- "$tmp"' EXIT
  cat > "$tmp/node-switch.py" <<'NODE_SWITCH_PY' || return 1
# @@EMBED:tools/node-switch.py@@
NODE_SWITCH_PY
  # Resolve relative overrides before embedding the path in persistent wrappers.
  [[ "$CONFIG_FILE" == /* ]] || CONFIG_FILE="$PWD/$CONFIG_FILE"
  install -d -m 755 "$lib" /usr/local/bin || return 1
  for cmd in vless hy2 restore; do
    {
      printf '#!/bin/bash\n# vps-network-tools node-switch\n'
      printf 'exec python3 -I %q %q %q' "$lib/node-switch.py" "$CONFIG_FILE" "$cmd"
      if [[ "$cmd" == restore ]]; then printf ' restore\n'; else printf ' "$@"\n'; fi
    } > "$tmp/$cmd" || return 1
  done
  install -m 700 "$tmp/node-switch.py" "$lib/node-switch.py" &&
    install -m 700 "$tmp/vless" "$tmp/hy2" /usr/local/bin/ &&
    install -m 700 "$tmp/restore" "$lib/node-switch-restore" || return 1
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then
    install -d -m 755 /etc/systemd/system/sing-box.service.d || return 1
    cat > /etc/systemd/system/sing-box.service.d/90-node-switch.conf <<'NODE_SWITCH_UNIT' || return 1
# vps-network-tools node-switch
[Unit]
After=nftables.service firewalld.service ufw.service
[Service]
ExecStartPre=/usr/local/libexec/vps-network-tools/node-switch-restore
NODE_SWITCH_UNIT
    systemctl daemon-reload || return 1
  else
    # Also works for an already installed OpenRC service, without rewriting its init script.
    cat > /etc/init.d/sing-box-node-switch <<'NODE_SWITCH_RC' || return 1
#!/sbin/openrc-run
# vps-network-tools node-switch
description="Restore sing-box ingress switches"
depend() { after nftables firewalld ufw; before sing-box; }
start() { /usr/local/libexec/vps-network-tools/node-switch-restore; }
NODE_SWITCH_RC
    chmod 755 /etc/init.d/sing-box-node-switch && rc-update add sing-box-node-switch default || return 1
  fi
  _ok2 'Node switches installed: vless on|off|status, hy2 on|off|status.'
)

