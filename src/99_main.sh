# Module: 99_main.sh — Installer entrypoint & INSTALLER_SOURCE_ONLY guard
# Reads: INSTALLER_SOURCE_ONLY, INSTALL_DAEMONIZED, INSTALL_LOG, MODE, CORE_IMPL, LOW_MEMORY, SELF_CHECK, SKIP_SSH_SETUP, HY2_*, LISTEN_ADDR, WORK_DIR, CONFIG_DIR, CONFIG_FILE
# Writes: CONFIG_DIR, CONFIG_FILE, INSTALL_LOG, INSTALL_INIT, INSTALL_PREVIOUS_HOP, ACTUAL_LISTEN_PORT, SERVICE_START_EPOCH, CONFIG_ACCEPTED, GOMEMLIMIT, GOGC
# Provides: main

main() {
  set -euo pipefail
  umask 077
  [[ "$(id -u)" == 0 ]] || { die 'Run as root'; return 1; }
  if [[ "${1:-}" == --install-switches && $# != 1 ]]; then
    die 'Usage: install_reality.sh --install-switches'; return 1
  fi
  INSTALL_LOG="${INSTALL_LOG:-/root/install_reality.log}"
  if [[ "${1:-}" == --uninstall ]]; then
    shift
    local purge_core=0 purge_acme=0 arg
    for arg in "$@"; do
      case "$arg" in
        --purge-core) purge_core=1 ;;
        --purge-acme) purge_acme=1 ;;
        *) die "Unknown --uninstall option: $arg (use --purge-core or --purge-acme)"; return 1 ;;
      esac
    done
    CONFIG_DIR="${CONFIG_DIR:-/etc/sing-box}"
    uninstall_all "$purge_core" "$purge_acme"
    return
  fi
  if [[ "${1:-}" == --install-switches ]]; then
    lock_installer || return 1
    CONFIG_DIR="${CONFIG_DIR:-/etc/sing-box}"
    CONFIG_FILE="${CONFIG_FILE:-$CONFIG_DIR/config.json}"
    install_node_switches
    return
  fi
  # A wizard waiting on a still-live terminal must not block another installer.
  local mem_kb=0 CF_API_TOKEN=''
  detect_install_memory
  export -n CF_API_TOKEN
  if [[ "${INSTALL_DAEMONIZED:-0}" != 1 ]]; then
    has_terminal || { die '需要在终端中运行，脚本会交互式询问配置'; return 1; }
    _cmd jq || install_wizard_jq || return 1
    run_wizard
  fi
  validate_install_mode "${MODE:-reality}" || return 1
  lock_installer || return 1
  if [[ -n "$CF_API_TOKEN" ]]; then
    # The detached rerun reads the root-only file, not a token from the environment.
    install -d -m 700 /root/.secrets || return 1
    printf 'dns_cloudflare_api_token = %s\n' "$CF_API_TOKEN" > /root/.secrets/cloudflare.ini || return 1
    chmod 600 /root/.secrets/cloudflare.ini || return 1
    unset CF_API_TOKEN
  fi
  # On disconnect, rerun with the same answers and write directly to a private log.
  touch "$INSTALL_LOG"; chmod 600 "$INSTALL_LOG"
  if [[ "${INSTALL_DAEMONIZED:-0}" == 1 ]]; then
    trap '' HUP
    exec >> "$INSTALL_LOG" 2>&1
  else
    trap restart_detached HUP
  fi
  # The wizard already provides jq; detached invocations must provide it too.
  _cmd jq || { die 'jq is required before transactional installation'; return 1; }
  init_settings
  init_install_transaction
  configure_logging_policy
  if [[ "$LOW_MEMORY" == 1 ]]; then
    _warn2 "有效内存 $((mem_kb / 1024)) MiB：使用停机安装以降低峰值；SIGKILL/OOM 或整容器退出不能靠 EXIT 回滚恢复。"
    _cmd apk || _warn2 'apt/dnf 自身可能超过内存限制；可用且获准时先准备临时 swap。'
  fi
  # Go's default heap target can exceed a 64 MB cgroup on its own; cap it for
  # every core invocation here and inherit it into the service definition below.
  if [[ "$mem_kb" =~ ^[0-9]+$ ]] && (( mem_kb > 0 && mem_kb < 196608 )); then
    export GOMEMLIMIT="${GOMEMLIMIT:-32MiB}" GOGC="${GOGC:-40}"
  fi
  # Stop before dependency installation and staging, with rollback already armed.
  pause_lowmem_cores
  lowmem_cgroup_guard
  # Local nftables hopping and sing-box config merging belong to the sing-box
  # path only; the lean cores have neither an nft helper nor a merged config.
  if [[ "$CORE_IMPL" != lean ]]; then
    hy2_hop_prepare
    validate_existing_config
  fi
  _cmd curl || install_packages curl ca-certificates
  if [[ "$CORE_IMPL" == lean ]]; then
    prepare_auxiliary_dependencies
    ACTUAL_LISTEN_PORT="${ACTUAL_LISTEN_PORT:-${HY2_LISTEN_PORT:-}}"
    if [[ "$MODE" == reality ]]; then select_reality_dest || return 1; fi
    lean_install_run
    return
  fi
  # Python is optional for listener formatting and the auxiliary node tools.
  if ! _cmd python3; then
    if [[ "$mem_kb" =~ ^[0-9]+$ ]] && (( mem_kb > 0 && mem_kb <= 131072 )); then
      _warn2 '低内存环境不自动安装 python3；shownode 将使用简化版，跳过 vless/hy2 开关。'
    elif _cmd pacman; then install_packages python || true
    else install_packages python3 || true
    fi
  fi
  if [[ "$MODE" == hy2 ]]; then
    _cmd openssl || install_packages openssl
    if ! _cmd ss; then
      if _cmd apk; then install_packages iproute2-ss
      elif _cmd dnf || _cmd yum; then install_packages iproute
      else install_packages iproute2; fi
    fi
    if ! _cmd ss; then
      die 'HY2 listener check requires ss'
      return 1
    fi
  fi
  prepare_auxiliary_dependencies
  stage_singbox
  if [[ "$MODE" == reality ]]; then select_reality_dest; generate_credentials; fi
  if [[ "$MODE" == hy2 ]]; then generate_hy2_credentials; fi
  # Avoid unset legacy port in HY2-only self-checks.
  ACTUAL_LISTEN_PORT="${ACTUAL_LISTEN_PORT:-${HY2_LISTEN_PORT:-}}"
  build_nodes
  probe_hy2_support
  stage_shownode
  if ! merge_candidate "$NEW_INBOUNDS" "$WORK_DIR/config.json" || ! prepare_outputs; then
    die "Configuration preflight failed for MODE=$MODE; see the diagnostics above. The live core and server config have not been replaced."
    return 1
  fi
  _ok2 "Core preflight passed for MODE=$MODE (server and client configuration checks)."
  if ! stage_output_publication; then
    die 'Could not prepare client file backups or staged outputs'; return 1
  fi
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then INSTALL_INIT=systemd
  else
    if _cmd apk && ! _cmd rc-service; then install_packages openrc; fi
    if ! _cmd rc-service || ! _cmd rc-update; then
      die 'Neither systemd nor OpenRC is available'
      return 1
    fi
    INSTALL_INIT=openrc
  fi
  if [[ "${HY2_RC_DEP:-}" == hy2-hop || "${HY2_HOP_ACTIVE:-0}" == 1 ]]; then
    if [[ -e /etc/hy2-hop/state.json || -L /etc/hy2-hop/state.json ||
          -e /etc/systemd/system/sing-box.service.d/hy2-hop.conf || -L /etc/systemd/system/sing-box.service.d/hy2-hop.conf ]]; then
      INSTALL_PREVIOUS_HOP=1
    elif [[ "$INSTALL_INIT" == openrc && -r /etc/init.d/sing-box ]] && grep -Fq 'hy2-hop' /etc/init.d/sing-box; then
      INSTALL_PREVIOUS_HOP=1
    fi
    snapshot_service hy2-hop
  fi
  snapshot_service sing-box
  # Keep whichever lean core serves the protocol this run is not touching.
  case "$MODE" in
    reality) stop_conflicting_cores sing-box hysteria ;;
    hy2)     stop_conflicting_cores sing-box xray ;;
    *)       validate_install_mode "$MODE"; return 1 ;;
  esac
  install_staged_singbox
  check_and_open_firewall
  hy2_hop_install
  commit_candidate "$WORK_DIR/config.json"
  if ! hy2_hop_configure; then
    die 'HY2 local forwarding could not be applied; rolling back the installation'; return 1
  fi
  SERVICE_START_EPOCH=$(date +%s)
  if start_service > "$WORK_DIR/service-start.log" 2>&1; then
    cat "$WORK_DIR/service-start.log"
  else
    tail -n 20 "$WORK_DIR/service-start.log" >&2
    save_install_diagnostics 'service-start' || true
    die 'Service start failed; restoring previous configuration'; return 1
  fi
  if [[ "$MODE" == hy2 ]]; then
    if ! hy2_check_listener; then
      save_install_diagnostics 'hy2-listener' || true
      die "HY2 [1/3] 未确认 sing-box 在 $LISTEN_ADDR UDP $HY2_LISTEN_PORT 监听；未执行握手，正在回滚。"; return 1
    fi
    _ok2 "HY2 [1/3] sing-box 正在 $LISTEN_ADDR UDP $HY2_LISTEN_PORT 监听。"
  fi
  # The self-check starts a second sing-box, so leave it opt-in on low-memory
  # machines: SELF_CHECK=1. It never relaxes production routing restrictions.
  if [[ "${SELF_CHECK:-0}" == 1 ]]; then
    if ! self_check; then
      save_install_diagnostics 'protocol-self-check' || true
      die 'Protocol self-check failed; restoring previous configuration'; return 1
    fi
  else
    _info2 '已跳过本机协议自检（默认关闭；需要时用 SELF_CHECK=1 运行）。'
  fi
  if ! publish_outputs; then
    die 'Could not publish client files; restoring previous client files and server configuration'; return 1
  fi
  CONFIG_ACCEPTED=1
  cat "$CONFIG_DIR/node_output.txt" || _warn2 "Could not print node details. See $CONFIG_DIR/node_output.txt."
  if ! _cmd python3; then
    # Keep the command name: print what was recorded at install time. It does not
    # re-read config.json, so later hand edits are not reflected.
    if { printf '#!/bin/sh\nexec cat %q\n' "$CONFIG_DIR/node_output.txt" > /usr/local/bin/shownode; } 2>/dev/null &&
       chmod 700 /usr/local/bin/shownode; then
      _info2 "无 python3：shownode 改为直接输出安装时的节点信息（$CONFIG_DIR/node_output.txt）。"
    else
      _warn2 "节点信息见 $CONFIG_DIR/node_output.txt。"
    fi
  elif ! install_shownode; then
    _warn2 '节点正在运行，但 shownode 元数据或命令安装失败 最新的客户端文件仍在配置目录中'
  fi
  if [[ "$LOW_MEMORY" == 1 ]]; then
    _info2 '低内存：跳过额外节点开关安装；可在维护窗口用 --install-switches 单独安装。'
  elif ! install_node_switches; then
    _warn2 '节点正在运行，但 vless/hy2 开关脚本无法安装 请使用 --install-switches 重试'
  fi
  setup_logrotate || _warn2 'logrotate 未配置，日志不会自动切割。'
  if [[ "${SKIP_SSH_SETUP:-0}" != 1 ]]; then
    setup_ssh_key || _warn2 '节点已安装，但 SSH 密钥辅助设置失败。'
    enable_pubkey_auth || _warn2 'SSH 公钥登录未自动启用'
    setup_alias || _warn2 '节点已安装，但辅助命令设置失败。'
  fi
  _ok2 "安装完成：MODE=$MODE. 查看 $CONFIG_DIR/node_output.txt 或运行 shownode"
}

if [[ "${INSTALLER_SOURCE_ONLY:-0}" != 1 ]]; then main "$@"; fi
