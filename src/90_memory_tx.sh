# Module: 90_memory_tx.sh — Cgroup memory detection, transaction init & low-memory core pausing
# Reads: MODE, CORE_IMPL, INSTALL_MEMORY_MB, CONFIG_DIR, CONFIG_FILE, SKIP_SSH_SETUP, INSTALL_DEPENDENCIES_PREPARED
# Writes: LOW_MEMORY, WORK_DIR, INSTALL_ACTIVE, INSTALL_PAUSED, INSTALL_INIT, INSTALL_LIVE_BIN, INSTALL_PATHS, INSTALL_PATH_ORIGINAL, INSTALL_DEPENDENCIES_PREPARED, BIN, CORE_STAGE_DIR, LEAN_STAGE_DIR
# Provides: cgroup_memory_directories, detect_install_memory, check_bootstrap_memory, init_install_transaction, core_was_paused, check_lean_migration, pause_lowmem_cores, prepare_auxiliary_dependencies

cgroup_memory_directories() {
  # Resolve this process in each visible memory-controller mount. Namespace
  # roots can hide ancestors; include every visible ancestor up to the mount.
  awk '
    FNR==NR {
      n=split($0,a,":");
      if(a[1]=="0" && a[2]=="") v2=a[3];
      if(a[2] ~ /(^|,)memory(,|$)/) v1=a[3];
      next
    }
    {
      sep=0; for(i=7;i<=NF;i++) if($i=="-") {sep=i;break}
      if(!sep) next;
      fs=$(sep+1); opts=$(sep+3); root=$4; mount=$5;
      p="";
      if(fs=="cgroup2") p=v2;
      else if(fs=="cgroup" && opts ~ /(^|,)memory(,|$)/) p=v1;
      if(p=="") next;
      if(root=="/") path=mount (p=="/"?"":p);
      else if(p==root) path=mount;
      else if(index(p,root "/")==1) path=mount substr(p,length(root)+1);
      else if(p=="/") path=mount;
      else next;
      if(path ~ /\\/) next;
      while(1) {
        if(!seen[path]++) print path;
        if(path==mount) break;
        sub(/\/[^/]+$/, "", path);
        if(length(path)<length(mount)) break;
      }
    }
  ' /proc/self/cgroup /proc/self/mountinfo 2>/dev/null
}

detect_install_memory() {
  local cgroup_bytes
  mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null) || mem_kb=0
  [[ "$mem_kb" =~ ^[0-9]+$ ]] || mem_kb=0
  if [[ -n "${INSTALL_MEMORY_MB:-}" ]]; then
    [[ "$INSTALL_MEMORY_MB" =~ ^[1-9][0-9]{0,5}$ ]] || { die 'INSTALL_MEMORY_MB must be a positive integer'; return 1; }
    if (( mem_kb == 0 || INSTALL_MEMORY_MB * 1024 < mem_kb )); then
      mem_kb=$((INSTALL_MEMORY_MB * 1024))
    fi
  fi
  # cgroup v1 and nested/ancestor limits remain common on NAT hosts.
  local limit dir
  local -a limits=(/sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes /sys/fs/cgroup/memory.limit_in_bytes)
  while IFS= read -r dir; do
    limits+=("$dir/memory.max" "$dir/memory.limit_in_bytes")
  done < <(cgroup_memory_directories)
  for limit in "${limits[@]}"; do
    if [[ -r "$limit" ]] && read -r cgroup_bytes < "$limit" &&
       [[ "$cgroup_bytes" =~ ^[1-9][0-9]{0,14}$ ]] &&
       (( cgroup_bytes >= 1024 && (mem_kb == 0 || cgroup_bytes / 1024 < mem_kb) )); then
      mem_kb=$((cgroup_bytes / 1024))
    fi
  done
  LOW_MEMORY=0
  if (( mem_kb > 0 && mem_kb <= 131072 )); then LOW_MEMORY=1; fi
}

check_bootstrap_memory() {
  # Never stop a service before the user has confirmed the wizard. If even the
  # wizard/lock needs packages, ask the operator to provide them during maintenance.
  detect_install_memory || return 1
  [[ "$LOW_MEMORY" == 1 ]] || return 0
  local proc exe
  for proc in /proc/[0-9]*; do
    exe=$(readlink "$proc/exe" 2>/dev/null) || continue
    exe=${exe% (deleted)}
    case "${exe##*/}" in sing-box|xray|hysteria)
      die '低内存且已有核心运行；缺少向导/锁依赖。请先在维护窗口安装 jq 和 flock，再重跑脚本（本次没有停止服务）。'
      return 1 ;;
    esac
  done
  return 0
}

init_install_transaction() {
  WORK_DIR=''; CORE_STAGE_DIR=''; LEAN_STAGE_DIR=''
  CONFIG_COMMITTED=0; CONFIG_ACCEPTED=0; OUTPUTS_PUBLISHING=0
  INSTALL_PATHS=(); INSTALL_PATH_ORIGINAL=(); INSTALL_ACTIVE=(); INSTALL_STARTED=()
  INSTALL_SNAPSHOTTED=(); INSTALL_PAUSED=()
  INSTALL_UFW_PORTS=(); INSTALL_FIREWALL_PERMANENT=(); INSTALL_FIREWALL_RUNTIME=()
  INSTALL_UFW_COMMENT=''; INSTALL_FIREWALL_ZONE=''; INSTALL_HOP_SNAPSHOT=0; INSTALL_PREVIOUS_HOP=0
  INSTALL_INIT=''
  INSTALL_PREVIOUS_BIN="${BIN:-/usr/local/bin/sing-box}"
  INSTALL_LIVE_BIN="$INSTALL_PREVIOUS_BIN"
  # Arm cleanup before any service can be paused or any package installed.
  trap cleanup_installer EXIT
  mkdir -p "$CONFIG_DIR" && chmod 700 "$CONFIG_DIR" || return 1
  WORK_DIR=$(mktemp -d "$CONFIG_DIR/.installer.XXXXXX") || return 1
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then INSTALL_INIT=systemd
  elif _cmd rc-service && _cmd rc-update; then INSTALL_INIT=openrc
  fi
}

core_was_paused() {
  local name
  for name in "${INSTALL_PAUSED[@]}"; do [[ "$name" != "$1" ]] || return 0; done
  return 1
}

check_lean_migration() {
  [[ "$CORE_IMPL" == lean ]] || return 0
  local kind=vless
  [[ "$MODE" != hy2 ]] || kind=hysteria2
  jq -e --arg kind "$kind" '
    (.inbounds | type == "array") and all(.inbounds[]; .type == $kind)
  ' "$CONFIG_FILE" >/dev/null || {
    die '切换独立核心会停止 sing-box 中未选择的入站；请先迁移其他入站，本次未停止服务。'
    return 1
  }
}

pause_lowmem_cores() {
  [[ "$LOW_MEMORY" == 1 ]] || return 0
  local name target=sing-box prior
  local -a names=()
  if [[ "$CORE_IMPL" == lean ]]; then
    if [[ "$MODE" == reality ]]; then target=xray; else target=hysteria; fi
    names=("$target" sing-box)
  elif [[ "$MODE" == reality ]]; then names=(sing-box xray)
  else names=(sing-box hysteria)
  fi
  # Validate the complete pause set before stopping anything, especially the
  # protection against dropping unrelated sing-box inbounds during migration.
  for name in "${names[@]}"; do
    if ! core_owned_by_us "$name"; then
      local proc exe
      for proc in /proc/[0-9]*; do
        exe=$(readlink "$proc/exe" 2>/dev/null) || continue
        exe=${exe% (deleted)}
        if [[ "${exe##*/}" == "$name" ]]; then
          die "发现 $name 正在运行但无法确认归属；低内存安装已停止，请先在维护窗口检查该服务。"
          return 1
        fi
      done
      continue
    fi
    [[ -n "$INSTALL_INIT" ]] || { die '无法确认旧核心的服务管理器，拒绝自动停机'; return 1; }
    if [[ "$name" == sing-box ]]; then
      check_lean_migration || return 1
      if [[ -x /usr/local/sbin/hy2-hop && -e /etc/hy2-hop/state.json ]]; then
        INSTALL_PREVIOUS_HOP=1
        snapshot_service hy2-hop || return 1
      fi
    fi
    snapshot_service "$name" || return 1
    prior=0
    local active
    for active in "${INSTALL_ACTIVE[@]}"; do [[ "$active" != "$name" ]] || prior=1; done
    [[ "$prior" == 1 ]] || { die "发现 $name 进程但服务状态不明确；请先手动检查，本次不停止它"; return 1; }
  done
  for name in "${names[@]}"; do
    core_owned_by_us "$name" || continue
    _warn2 "低内存维护：暂停 $name 及其全部入站，依赖安装和下载期间节点暂不可用；普通失败将尝试恢复旧服务。"
    # Preserve the executable without copying its entire contents into page cache.
    backup_install_path "/usr/local/bin/$name" link || return 1
    INSTALL_PAUSED+=("$name")
    change_service_state stop "$name" || return 1
  done
}

prepare_auxiliary_dependencies() {
  # Do not install optional packages while the freshly started core is resident.
  if [[ "$CORE_IMPL" == singbox && "$LOW_MEMORY" != 1 ]] && _cmd python3; then
    if ! _cmd ss; then
      if _cmd apk; then install_packages iproute2-ss || true
      elif _cmd dnf || _cmd yum; then install_packages iproute || true
      else install_packages iproute2 || true; fi
    fi
    _cmd nft || install_packages nftables || true
  fi
  if [[ "${LOGROTATE_NEEDED:-0}" == 1 ]]; then
    _cmd logrotate || install_packages logrotate || _warn2 'logrotate 安装失败；不会在核心启动后重试安装。'
  fi
  if [[ "${SKIP_SSH_SETUP:-0}" != 1 ]] && ! _cmd ssh-keygen; then
    if _cmd apk || _cmd zypper || _cmd pacman; then install_packages openssh || true
    elif _cmd dnf || _cmd yum; then install_packages openssh-clients || true
    else install_packages openssh-client || true; fi
  fi
  INSTALL_DEPENDENCIES_PREPARED=1
  return 0
}

