# Module: 70_wizard.sh — Installer lock, jq bootstrap, HUP detach/cleanup & interactive wizard
# Reads: WIZARD_INPUT, INSTALL_LOG, INSTALL_DAEMONIZED, WORK_DIR, CORE_STAGE_DIR, LEAN_STAGE_DIR, CONFIG_ACCEPTED, OUTPUTS_PUBLISHING, LOW_MEMORY
# Writes: MODE, CORE_IMPL, SERVER_IP, NODE_NAME, LISTEN_PORT, ACTUAL_LISTEN_PORT, REALITY_SERVER_NAME, HY2_*, ACME_EMAIL, CF_API_TOKEN
# Provides: lock_installer, install_wizard_jq, cleanup_install_files, cleanup_installer, restart_detached, has_terminal, ask_*, check_*, hy2_confirmation, run_wizard

lock_installer() {
  local lock_file=/run/install-reality.lock status=0
  if ! _cmd flock; then
    [[ "${INSTALL_DEPENDENCIES_PREPARED:-0}" != 1 ]] || { die 'flock missing after dependency preparation'; return 1; }
    check_bootstrap_memory || return 1
    if _cmd apk; then install_packages flock || return 1
    else install_packages util-linux || return 1; fi
  fi
  _cmd flock || { die 'flock is required for the installer lock'; return 1; }
  [[ ! -L "$lock_file" ]] || { die "Unsafe installer lock: $lock_file"; return 1; }
  # The detached Bash inherits fd 8 and its lock from the foreground installer.
  if [[ "${INSTALL_DAEMONIZED:-0}" != 1 || ! /proc/$$/fd/8 -ef "$lock_file" ]]; then
    exec 8>>"$lock_file" || { die "无法打开安装锁文件 $lock_file。后台日志：$INSTALL_LOG"; return 1; }
  fi
  # BusyBox and util-linux both support nonblocking locks on a file descriptor.
  flock -n 8 || status=$?
  case "$status" in
    0) return 0 ;;
    1) die "无法取得安装锁 $lock_file（flock 退出码 1）。锁可能被占用，也可能是系统错误。若已有安装在运行，请等待结束。后台日志：$INSTALL_LOG" ;;
    *) die "无法取得安装锁 $lock_file（flock 退出码 $status）。后台日志：$INSTALL_LOG" ;;
  esac
}

install_wizard_jq() (
  # Release fd 8 when preflight ends, before the wizard waits for input.
  lock_installer || return 1
  if ! _cmd jq; then
    check_bootstrap_memory || return 1
    install_packages jq
  fi
)

cleanup_install_files() {
  local preserve_work_dir=0
  # Hand the cgroup's memory.high back before anything else, so a failed run
  # never leaves the whole container throttled.
  lowmem_guard_release
  if [[ "${CONFIG_ACCEPTED:-0}" != 1 ]]; then
    if [[ "${OUTPUTS_PUBLISHING:-0}" == 1 ]] && ! rollback_outputs; then
      _warn2 "Could not restore all client files. Remaining backups: $WORK_DIR/previous-outputs"
      preserve_work_dir=1
    fi
    if [[ -n "${WORK_DIR:-}" ]] && ! rollback_install_system; then
      _warn2 "System rollback incomplete. Recovery files: $WORK_DIR"
      if [[ -f "$WORK_DIR/system-backup/paths.tsv" ]]; then
        _warn2 "System backup index: $WORK_DIR/system-backup/paths.tsv"
      fi
      if [[ -n "${CONFIG_BACKUP:-}" ]]; then _warn2 "Server config backup: $CONFIG_BACKUP"; fi
      preserve_work_dir=1
    fi
  fi
  if [[ "$preserve_work_dir" == 0 && -n "${WORK_DIR:-}" ]]; then rm -rf -- "$WORK_DIR" || return 1; fi
  if [[ -n "${CORE_STAGE_DIR:-}" ]]; then rm -rf -- "$CORE_STAGE_DIR" || return 1; fi
  if [[ -n "${LEAN_STAGE_DIR:-}" ]]; then rm -rf -- "$LEAN_STAGE_DIR" || return 1; fi
  return "$preserve_work_dir"
}

cleanup_installer() {
  local status=$?
  trap '' HUP
  trap - EXIT
  cleanup_install_files || status=1
  exit "$status"
}

restart_detached() {
  # Finish foreground cleanup before the child starts, keeping fd 8 open throughout.
  trap '' HUP
  trap - EXIT
  if ! cleanup_install_files; then
    _warn2 'Background restart stopped because installer cleanup failed.'
    exit 1
  fi
  INSTALL_DAEMONIZED=1 nohup bash "${BASH_SOURCE[0]}" </dev/null >> "$INSTALL_LOG" 2>&1 &
  printf '[*] Continuing in background; log: %s\n' "$INSTALL_LOG" >&2 || true
  exit 0
}

# Interactive setup, the only flow. Answers are exported under the variable names the
# installer uses, so the detached rerun (INSTALL_DAEMONIZED=1) inherits them and never prompts.
WIZARD_INPUT="${WIZARD_INPUT:-/dev/tty}"

has_terminal() { { : < "$WIZARD_INPUT"; } 2>/dev/null; }

ask_line() {
  # ask_line PROMPT DEFAULT -> ANSWER. Enter accepts DEFAULT.
  local line
  if [[ -n "$2" ]]; then printf '%s [%s]: ' "$1" "$2" >&2; else printf '%s: ' "$1" >&2; fi
  IFS= read -r -u 3 line || { die '没有终端输入，无法交互；请在终端中运行脚本'; exit 1; }
  # Drop bracketed-paste markers and CR that a terminal may leave in the buffer after a paste.
  line=${line//$'\e[200~'/}; line=${line//$'\e[201~'/}; line=${line//$'\r'/}
  ANSWER="${line:-$2}"
}

ask_valid() {
  # ask_valid PROMPT DEFAULT CHECK -> ANSWER. CHECK prints the accepted value or fails.
  local out
  while :; do
    ask_line "$1" "$2"
    if out=$("$3" "$ANSWER"); then ANSWER="$out"; return 0; fi
  done
}

ask_choice() {
  # ask_choice PROMPT DEFAULT CHECK OPTION... -> ANSWER
  # The question line comes first with the bracketed default, the numbered
  # options are indented underneath, and the answer is read at a "> " prompt.
  local prompt="$1" def="$2" check="$3" out line opt
  shift 3
  printf '\n  %s [%s]:\n' "$prompt" "$def" >&2
  for opt in "$@"; do printf '    %s\n' "$opt" >&2; done
  while :; do
    printf '> ' >&2
    IFS= read -r -u 3 line || { die '没有终端输入，无法交互；请在终端中运行脚本'; exit 1; }
    line=${line//$'\e[200~'/}; line=${line//$'\e[201~'/}; line=${line//$'\r'/}
    ANSWER="${line:-$def}"
    if out=$("$check" "$ANSWER"); then ANSWER="$out"; return 0; fi
  done
}

check_mode() {
  case "$1" in
    1) printf 'reality\n' ;;
    2) printf 'hy2\n' ;;
    *) die '请输入 1 或 2'; return 1 ;;
  esac
}

check_server_ip() { validate_host "$1" SERVER_IP && printf '%s\n' "$1"; }

check_reality_name() {
  if [[ -n "$1" ]]; then validate_host "$1" REALITY_SERVER_NAME || return 1; fi
  printf '%s\n' "$1"
}

check_hy2_ports() { ( normalize_hy2_ports "$1" ) && printf '%s\n' "$1"; }

hy2_confirmation() {
  local public_ports
  public_ports=$(jq -r 'map(if .[0]==.[1] then (.[0]|tostring) else "\(.[0])-\(.[1])" end) | join(",")' <<< "$HY2_INTERVALS_JSON") || return 1
  printf 'HY2 本机监听：%s/UDP\n' "$HY2_LISTEN_PORT"
  printf 'HY2 客户端连接 / 云安全组应放行的公网端口：%s（UDP）\n' "$public_ports"
  if (( HY2_PORT_COUNT == 1 )); then
    if [[ "$HY2_LISTEN_PORT" == "$HY2_SINGLE_PORT" ]]; then
      printf '%s\n' 'HY2 转发：单端口，不需要本机跳跃转发。'
    else
      printf 'HY2 转发：请在服务商面板将公网 UDP %s 映射到本机 UDP %s。\n' "$HY2_SINGLE_PORT" "$HY2_LISTEN_PORT"
    fi
  elif [[ "$HY2_PORT_HOPPING_MODE" == local ]]; then
    printf '%s\n' 'HY2 转发：脚本用本机 nftables 将这些公网 UDP 端口转到本机监听端口；云安全组只负责放行。'
  else
    printf '%s\n' 'HY2 转发：请在服务商面板将所有上述公网 UDP 端口映射到本机监听端口；脚本不做本机转发。'
  fi
  printf 'HY2 混淆：%s；TLS SNI：%s\n' "$HY2_OBFS" "$HY2_SNI"
  if [[ "${HY2_CERT_MODE:-self}" == le && "${CORE_IMPL:-singbox}" == lean ]]; then
    printf "HY2 证书：Let's Encrypt（Hysteria 内置 ACME + Cloudflare DNS 验证，注册邮箱 %s）\\n" "$ACME_EMAIL"
  elif [[ "${HY2_CERT_MODE:-self}" == le ]]; then
    printf "HY2 证书：Let's Encrypt（acme.sh + Cloudflare DNS 验证，注册邮箱 %s）\\n" "$ACME_EMAIL"
  else
    printf 'HY2 证书：自签名（客户端内嵌证书）\n'
  fi
}

check_core() {
  case "$1" in
    1) printf 'singbox\n' ;;
    2) printf 'lean\n' ;;
    *) die '请输入 1 或 2'; return 1 ;;
  esac
}

check_hop_mode() {
  case "$1" in
    1) printf 'local\n' ;;
    2) printf 'external\n' ;;
    *) die '请输入 1 或 2'; return 1 ;;
  esac
}

check_duration() {
  [[ "$1" =~ ^[1-9][0-9]*[smh]$ ]] || { die '跳跃间隔格式如 30s、5m、1h'; return 1; }
  printf '%s\n' "$1"
}

check_obfs() {
  case "$1" in
    1) printf 'gecko\n' ;;
    2) printf 'salamander\n' ;;
    3) printf 'none\n' ;;
    *) die '请输入 1、2 或 3'; return 1 ;;
  esac
}

ask_secret() {
  # ask_secret PROMPT -> ANSWER without echo, read from the wizard terminal.
  local line
  printf '%s: ' "$1" >&2
  IFS= read -r -s -u 3 line || { die '没有终端输入，无法读取令牌'; return 1; }
  printf '\n' >&2
  # Pasted tokens can carry bracketed-paste markers, CR or stray whitespace; none belong in a secret.
  line=${line//$'\e[200~'/}; line=${line//$'\e[201~'/}; line=${line//[[:space:]]/}
  ANSWER="$line"
}

check_cert_mode() {
  case "$1" in
    1) printf 'self\n' ;;
    2) printf 'le\n' ;;
    *) die '请输入 1 或 2'; return 1 ;;
  esac
}

check_email() {
  [[ "$1" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { die '邮箱格式不正确'; return 1; }
  printf '%s\n' "$1"
}

check_sni() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || { die 'SNI 必须是不含空格的域名'; return 1; }
  if [[ "${HY2_CERT_MODE:-self}" == le ]]; then
    [[ "$1" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && "$1" != *.local ]] || { die "Let's Encrypt 需要真实域名，例如 hy2-a.example.com"; return 1; }
  fi
  printf '%s\n' "$1"
}

run_wizard() {
  local detected_ip core_opt2
  exec 3< "$WIZARD_INPUT" || return 1
  printf '\n回车使用方括号里的默认值。\n' >&2
  ask_choice '安装协议类型' 1 check_mode \
    '1) VLESS (Reality)' '2) HY2 (Hysteria2)'
  MODE=$ANSWER
  # Name the second core after what this run will actually install.
  case "$MODE" in
    reality) core_opt2='独立Xray二进制' ;;
    hy2)     core_opt2='独立Hysteria二进制' ;;
    *)       validate_install_mode "$MODE"; return 1 ;;
  esac
  if [[ "${LOW_MEMORY:-0}" == 1 ]]; then
    _warn2 '低内存建议考虑独立核心；HY2 独立核心需要真实域名和 Cloudflare 令牌。不会自动切换内核。'
  fi
  ask_choice '选择内核' 1 check_core \
    '1) sing-box' "2) $core_opt2"
  CORE_IMPL=$ANSWER
  detected_ip=$(curl -4 -fsS --connect-timeout 5 -m 8 https://api.ipify.org 2>/dev/null || true)
  ask_valid '服务器公网 IP' "$detected_ip" check_server_ip; SERVER_IP=$ANSWER
  ask_line '节点名称' "$MODE-$(hostname)"; NODE_NAME=$ANSWER

  if [[ "$MODE" == reality ]]; then
    ask_valid 'Reality 本机监听 TCP 端口' 443 normalize_port; ACTUAL_LISTEN_PORT=$ANSWER
    ask_valid 'Reality 客户端连接端口（有 NAT 端口映射时才需要改）' "$ACTUAL_LISTEN_PORT" normalize_port; LISTEN_PORT=$ANSWER
    ask_valid 'Reality 伪装域名（留空自动选择）' '' check_reality_name; REALITY_SERVER_NAME=$ANSWER
  fi
  if [[ "$MODE" == hy2 ]]; then
    ask_valid 'HY2 本机监听 UDP 端口' 443 normalize_port; HY2_LISTEN_PORT=$ANSWER
    ask_valid 'HY2 对外 UDP 端口（多个用逗号，如 30116,30120,30122）' "$HY2_LISTEN_PORT" check_hy2_ports; HY2_SERVER_PORTS=$ANSWER
    normalize_hy2_ports "$HY2_SERVER_PORTS" || return 1
    HY2_PORT_HOPPING_MODE=external
    if (( HY2_PORT_COUNT > 1 )); then
      if [[ "$CORE_IMPL" != lean ]]; then
        ask_valid '跳跃由谁处理（1 本机 nftables / 2 外部 NAT 映射）' 1 check_hop_mode; HY2_PORT_HOPPING_MODE=$ANSWER
      fi
      ask_valid '跳跃间隔' 30s check_duration; HY2_HOP_INTERVAL=$ANSWER
    fi
    ask_valid 'HY2 混淆（1 gecko / 2 salamander / 3 none）' 1 check_obfs; HY2_OBFS=$ANSWER
    if [[ "$CORE_IMPL" == lean ]]; then
      HY2_CERT_MODE=le
      ask_valid 'HY2 域名（Let'"'"'s Encrypt 需要，例如 hy2.example.com）' '' check_sni; HY2_SNI=$ANSWER
    else
      ask_valid "证书方式（1 自签名 / 2 Let's Encrypt）" 1 check_cert_mode; HY2_CERT_MODE=$ANSWER
      ask_valid 'HY2 TLS 伪装 SNI' hy2.local check_sni; HY2_SNI=$ANSWER
    fi
    if [[ "$HY2_CERT_MODE" == le ]]; then
      ask_valid "Let's Encrypt 注册邮箱" '' check_email; ACME_EMAIL=$ANSWER
      ask_secret 'Cloudflare API 令牌（建议只授权这一个 zone 的 Zone:DNS:Edit，输入不显示）' || return 1
      CF_API_TOKEN=$ANSWER
      [[ -n "$CF_API_TOKEN" ]] || { die 'Cloudflare API 令牌不能为空'; return 1; }
    fi
  fi

  printf '\n--- 配置确认 ---\nMode: %s\nServer IP: %s\nNode name: %s\n' "$MODE" "$SERVER_IP" "$NODE_NAME" >&2
  if [[ "$MODE" == reality ]]; then
    printf 'Reality: 本机端口 %s，客户端端口 %s，伪装域名 %s\n' "$ACTUAL_LISTEN_PORT" "$LISTEN_PORT" "${REALITY_SERVER_NAME:-自动选择}" >&2
  fi
  if [[ "$MODE" == hy2 ]]; then
    hy2_confirmation >&2 || return 1
  fi
  ask_line '确认开始安装？(y/n)' y
  case "$ANSWER" in
    y|Y|yes|YES) ;;
    *) _info2 '已取消，未安装节点；向导所需的依赖包可能已安装。'; exit 0 ;;
  esac
  exec 3<&-
  export CORE_IMPL MODE SERVER_IP NODE_NAME ACTUAL_LISTEN_PORT LISTEN_PORT REALITY_SERVER_NAME
  export HY2_LISTEN_PORT HY2_SERVER_PORTS HY2_PORT_HOPPING_MODE HY2_HOP_INTERVAL HY2_OBFS HY2_SNI HY2_CERT_MODE ACME_EMAIL
}

