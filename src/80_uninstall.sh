# Module: 80_uninstall.sh — Ownership-verified uninstall flow & nftables table cleanup
# Reads: CONFIG_DIR
# Writes: removes owned services, binaries (with purge), acme/config state, firewall/nftables rules & aliases
# Provides: uninstall_file_owned, uninstall_remove_owned, uninstall_remove_link, uninstall_nft_table, uninstall_all

# Uninstall-only helpers; tests may source this block without running main.
uninstall_file_owned() {
  local path="$1" text
  [[ -f "$path" && ! -L "$path" && ! -L "${path%/*}" ]] || return 1
  [[ $(stat -c %u -- "$path" 2>/dev/null) == 0 ]] || return 1
  local mode
  mode=$(stat -c %a -- "$path" 2>/dev/null) || return 1
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) || return 1
  text=$(cat -- "$path") || return 1
  case "$path" in
    /usr/local/bin/vless|/usr/local/bin/hy2|/usr/local/libexec/vps-network-tools/node-switch.py|/usr/local/libexec/vps-network-tools/node-switch-restore|/etc/systemd/system/sing-box.service.d/90-node-switch.conf|/etc/init.d/sing-box-node-switch)
      grep -qxF '# vps-network-tools node-switch' "$path" ;;
    /usr/local/sbin/hy2-hop)
      [[ "$text" == *$'D=/etc/hy2-hop\nSTATE=$D/state.json\nNAT_STATE=$D/nat.json\nTABLE=hy2_hopping\n'* && "$text" == *'hy2-hop v2 owned'* ]] ;;
    /etc/systemd/system/sing-box-acme-renew.service)
      [[ "$text" == $'[Unit]\nDescription=Renew Let\'s Encrypt certificate for sing-box\nAfter=network-online.target\n[Service]\nType=oneshot\nEnvironment=HOME=/root\nExecStart=/root/.acme.sh/acme.sh --cron --home /root/.acme.sh' ]] ;;
    /etc/systemd/system/sing-box-acme-renew.timer)
      [[ "$text" == $'[Unit]\nDescription=Daily sing-box certificate renewal check\n[Timer]\nOnCalendar=daily\nRandomizedDelaySec=1h\nPersistent=true\n[Install]\nWantedBy=timers.target' ]] ;;
    /etc/periodic/daily/acme-renew)
      [[ "$text" == $'#!/bin/sh\nHOME=/root /root/.acme.sh/acme.sh --cron --home /root/.acme.sh >/dev/null 2>&1' ]] ;;
    /etc/cron.d/sing-box-acme)
      [[ "$text" == '17 3 * * * root HOME=/root /root/.acme.sh/acme.sh --cron --home /root/.acme.sh >/dev/null 2>&1' ]] ;;
    /etc/systemd/system/hy2-hop.service)
      [[ "$text" == $'[Unit]\nDescription=HY2 local UDP forwarding\nAfter=network-online.target\nWants=network-online.target\nBefore=sing-box.service\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/hy2-hop restore\nRemainAfterExit=yes\n[Install]\nWantedBy=multi-user.target' ]] ;;
    /etc/systemd/system/sing-box.service.d/hy2-hop.conf)
      [[ "$text" == $'[Unit]\nRequires=hy2-hop.service\nAfter=hy2-hop.service\n[Service]\nExecStartPre=/usr/local/sbin/hy2-hop restore' ]] ;;
    /etc/init.d/hy2-hop)
      [[ "$text" == $'#!/sbin/openrc-run\nname="hy2-hop"\ndepend() { use net; before sing-box; }\nstart() { /usr/local/sbin/hy2-hop restore; }\nstop() { return 0; }' ]] ;;
    /root/.secrets/cloudflare.ini)
      [[ "$text" != *$'\n'* && "$text" =~ ^dns_cloudflare_api_token\ =\ [a-zA-Z0-9_-]{10,}$ ]] ;;
    *) return 1 ;;
  esac
}

uninstall_remove_owned() {
  local path="$1"
  [[ -e "$path" || -L "$path" ]] || return 0
  if uninstall_file_owned "$path"; then
    rm -f -- "$path" || { _warn2 "Could not remove $path"; return 1; }
  else
    _warn2 "Kept unverified/foreign file: $path"
    return 1
  fi
}

uninstall_remove_link() {
  local link="$1" target="$2"
  [[ -e "$link" || -L "$link" ]] || return 0
  if [[ -L "$link" && "$link" -ef "$target" ]] && uninstall_file_owned "$target"; then
    rm -f -- "$link" || _warn2 "Could not remove $link"
  else
    _warn2 "Kept unverified service link/file: $link"
  fi
}

uninstall_nft_table() {
  # 0 = absent/deleted; nonzero = retained/error. Never executes installed code.
  local table="$1" state="$2" rules verdict
  case "$table:$state" in
    hy2_hopping:/etc/hy2-hop/nat.json|sing_box_node_switch:/etc/sing-box-node-switch/state.json) ;;
    *) _warn2 'Refusing an unexpected uninstall nft target'; return 1 ;;
  esac
  if ! _cmd nft || ! _cmd python3; then
    _warn2 "Kept inet $table: nft/python3 unavailable for ownership verification"
    return 1
  fi
  rules=$(nft -j -n list ruleset) || { _warn2 "Kept inet $table: cannot inspect nftables"; return 1; }
  if ! verdict=$(python3 -I - "$table" "$state" 3<<< "$rules" <<'UNINSTALL_NFT_PY'
# @@EMBED:tools/uninstall-nft.py@@
UNINSTALL_NFT_PY
  ); then
    _warn2 "Kept foreign/unverified inet $table (ownership fingerprint missing, unsafe or mismatched)"
    return 1
  fi
  [[ "$verdict" != absent ]] || return 0
  [[ "$verdict" == owned ]] || return 1
  nft delete table inet "$table" || { _warn2 "Could not remove verified inet $table"; return 1; }
}

uninstall_all() {
  local purge_core="${1:-0}" purge_acme="${2:-0}" path name kind unit link confirm
  local hop_clean=0 switch_clean=0
  [[ "$(id -u)" == 0 ]] || { die 'Run as root'; return 1; }
  printf '%s\n' 'Removes verified installer forwarding, switches, renewal units and tools.'
  printf '%s\n' 'Unverified services/configuration/tools and all pre-installer backups are kept with warnings.'
  printf '%s\n' '--purge-acme removes /root/.acme.sh and only a verified /root/.secrets/cloudflare.ini.'
  printf '%s\n' 'sshd_config and authorized_keys are never touched.'
  printf '%s' 'Type UNINSTALL to continue: '
  IFS= read -r confirm || confirm=''
  [[ "$confirm" == UNINSTALL ]] || { _info2 '已取消，没有做任何修改。'; return 0; }
  lock_installer || return 1

  # Stop renewal BEFORE any files/hooks/certificates can disappear. Each unit
  # must independently match; an unrelated same-name unit is never stopped.
  for kind in timer service; do
    unit="/etc/systemd/system/sing-box-acme-renew.$kind"
    if uninstall_file_owned "$unit"; then
      if _cmd systemctl && [[ -d /run/systemd/system ]]; then
        if ! systemctl disable --now "sing-box-acme-renew.$kind" >/dev/null 2>&1; then
          _warn2 "Cannot stop renewal $kind; uninstall aborted before deleting files"
          return 1
        fi
      fi
      for name in timers multi-user; do
        uninstall_remove_link "/etc/systemd/system/$name.target.wants/sing-box-acme-renew.$kind" "$unit"
      done
    fi
  done
  for name in hy2-hop sing-box-node-switch; do
    for kind in systemd openrc; do
      if [[ "$kind" == systemd ]]; then unit="/etc/systemd/system/$name.service"
      else unit="/etc/init.d/$name"; fi
      uninstall_file_owned "$unit" || continue
      if [[ "$kind" == systemd ]] && _cmd systemctl && [[ -d /run/systemd/system ]]; then
        systemctl disable --now "$name.service" >/dev/null 2>&1 || { _warn2 "Cannot stop $name; uninstall aborted"; return 1; }
      elif [[ "$kind" == openrc ]] && _cmd rc-service; then
        rc-service "$name" stop >/dev/null 2>&1 || { _warn2 "Cannot stop $name; uninstall aborted"; return 1; }
        if _cmd rc-update; then rc-update del "$name" default >/dev/null 2>&1 || true; fi
      fi
      if [[ "$kind" == systemd ]]; then link="/etc/systemd/system/multi-user.target.wants/$name.service"
      else link="/etc/runlevels/default/$name"; fi
      uninstall_remove_link "$link" "$unit"
    done
  done
  uninstall_nft_table hy2_hopping /etc/hy2-hop/nat.json && hop_clean=1
  uninstall_nft_table sing_box_node_switch /etc/sing-box-node-switch/state.json && switch_clean=1

  for path in /etc/systemd/system/sing-box-acme-renew.timer \
    /etc/systemd/system/sing-box-acme-renew.service \
    /etc/periodic/daily/acme-renew /etc/cron.d/sing-box-acme; do
    uninstall_remove_owned "$path" || true
  done
  if [[ "$hop_clean" == 1 ]]; then
    for path in /etc/systemd/system/hy2-hop.service /etc/init.d/hy2-hop \
      /etc/systemd/system/sing-box.service.d/hy2-hop.conf /usr/local/sbin/hy2-hop; do
      uninstall_remove_owned "$path" || true
    done
  fi
  if [[ "$switch_clean" == 1 ]]; then
    for path in /etc/systemd/system/sing-box-node-switch.service /etc/init.d/sing-box-node-switch \
      /etc/systemd/system/sing-box.service.d/90-node-switch.conf \
      /usr/local/bin/vless /usr/local/bin/hy2 \
      /usr/local/libexec/vps-network-tools/node-switch-restore \
      /usr/local/libexec/vps-network-tools/node-switch.py; do
      uninstall_remove_owned "$path" || true
    done
  fi
  # Do not recursively delete shared directories, merged configs, distro cron
  # tools or unmarked core units/binaries. Familiar paths are not proof.
  for path in /etc/systemd/system/sing-box.service /etc/init.d/sing-box \
    /etc/systemd/system/xray.service /etc/init.d/xray \
    /etc/systemd/system/hysteria.service /etc/init.d/hysteria \
    /etc/init.d/crond-standalone /etc/periodic/daily/logrotate \
    /etc/logrotate.d/sing-box /usr/local/bin/shownode /usr/local/bin/sshkey /usr/local/bin/closepwd \
    /usr/local/libexec/vps-network-tools /etc/hy2-hop /etc/sing-box-node-switch "${CONFIG_DIR:-/etc/sing-box}"; do
    if [[ -e "$path" || -L "$path" ]]; then _warn2 "Kept unverified/shared path (including any backups): $path"; fi
  done
  rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
  # Reload AFTER removing verified units and drop-ins.
  if _cmd systemctl; then systemctl daemon-reload >/dev/null 2>&1 || _warn2 'systemd daemon-reload failed'; fi

  if [[ "$purge_core" == 1 ]]; then
    for path in /usr/local/bin/sing-box /usr/local/bin/xray /usr/local/bin/hysteria; do
      if [[ -e "$path" || -L "$path" ]]; then _warn2 "Kept $path: no binary ownership fingerprint; remove manually after review"; fi
    done
  else
    _info2 'Core binaries kept (no reliable ownership fingerprint).'
  fi
  if [[ "$purge_acme" == 1 ]]; then
    if [[ -L /root/.acme.sh ]]; then
      _warn2 'Kept symlink /root/.acme.sh; refusing to purge an unverified target'
    else
      rm -rf -- /root/.acme.sh || _warn2 'Could not remove /root/.acme.sh'
    fi
    uninstall_remove_owned /root/.secrets/cloudflare.ini || true
    # Never remove unrelated secrets or follow a symlinked secrets directory.
    if [[ ! -L /root/.secrets ]]; then rmdir /root/.secrets 2>/dev/null || true; fi
  else
    _info2 'Kept /root/.acme.sh and /root/.secrets/cloudflare.ini (add --purge-acme to purge verified state).'
  fi
  _info2 'Shell aliases, core services/configs, pre-installer backups and /var/log/sing-box.log were preserved.'
  _ok2 'Uninstall finished; review the kept-path warnings for manual cleanup.'
}

