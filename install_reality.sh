#!/usr/bin/env bash
# sing-box 节点安装脚本（交互式：在终端运行并回答问题）
# 每次运行选择一个协议：VLESS (Reality) 或 HY2
# 每次运行会重新生成所选节点的凭据，未选中的入站配置保留
# TLS 密钥对可重用
# SSH 文件默认保留。SSH_KEY_REGENERATE=1 备份旧密钥文件
# 并追加新公钥；SSH_KEY_DELETE=1 或 sshkey --delete 为可选删除
# 不会更改 sshd 密码认证；HY2 本地模式拥有独立的 NAT 表
# HY2 Let's Encrypt 证书使用 acme.sh（纯 shell，占用几 MB 内存），采用 Cloudflare DNS-01 验证
# 本地协议自检默认关闭；使用 SELF_CHECK=1 运行以启用
# INSTALL_MEMORY_MB=128 可收紧内存估算；SKIP_SSH_SETUP=1 跳过 SSH 辅助设置
# 现有安装：--install-switches 仅安装 vless/hy2 开关脚本
# 卸载：--uninstall，加上 --purge-core / --purge-acme 可删除二进制文件和 acme.sh 状态
# 安全的单元测试：INSTALLER_SOURCE_ONLY=1 source ./install_reality.sh

# Module: 00_header.sh — Core helpers, validators, init_settings, downloads & lowmem streaming
# Reads: MODE, CORE_IMPL, SERVER_IP, LISTEN_ADDR, CONFIG_DIR, HY2_*, MIN_CORE_VERSION, INSTALL_MEMORY_MB
# Writes: normalized config defaults, HY2_INTERVALS_JSON, HY2_PORTS_JSON, HY2_PORT_COUNT, HY2_SINGLE_PORT, LOWMEM_*, CORE_STAGE_DIR
# Provides: _info2/_ok2/_err2/_warn2/_cmd/fail/die, normalize_port, normalize_hy2_ports, validate_host, validate_install_mode, init_settings, install_packages, robust_download, core_version_ge, latest_core_version, required_core_version, read_core_version, core_asset_digest, lowmem_cgroup_guard, lowmem_guard_release, lowmem_reclaim, write_bounded, stream_core_asset, core_stage_root

if [ -z "${BASH_VERSION:-}" ]; then
  printf '%s\\n' '请使用 bash 运行此脚本：bash install_reality.sh' >&2
  return 1 2>/dev/null || exit 1
fi

_info2() { printf '[*] %s\n' "$*"; }
_ok2() { printf '[OK] %s\n' "$*"; }
_err2() { printf '[!] %s\n' "$*" >&2; }
_warn2() { _err2 "$@"; }
_cmd() { command -v "$1" >/dev/null 2>&1; }

fail() { _err2 "$*"; return 1; }

die() { _err2 "$@"; return 1; }

normalize_port() {
  local p="$1"
  [[ -n "$p" ]] || { die '端口不能为空'; return 1; }
  [[ "$p" =~ ^[0-9]+$ ]] || { die "端口必须是纯数字：$p"; return 1; }
  # Strip arbitrary leading zeroes before arithmetic, avoiding octal/overflow.
  while [[ ${#p} -gt 1 && "$p" == 0* ]]; do p="${p#0}"; done
  if [[ ${#p} -gt 5 ]] || (( 10#$p < 1 || 10#$p > 65535 )); then
    die "端口 $p 超出范围：只能是 1-65535（你输入了 ${#p} 位数字）"
    return 1
  fi
  printf '%s\n' "$((10#$p))"
}

normalize_hy2_ports() {
  local spec="$1" token start end result='[]' count=0 only=0 n=0
  [[ -n "$spec" ]] || { die '对外端口不能为空'; return 1; }
  [[ "$spec" =~ ^[0-9,:-]+$ && "$spec" != ,* && "$spec" != *, && "$spec" != *,,* ]] || { die "对外端口写法不对：用逗号分隔，例如 443 或 30116,30120,30122 或 30000-30100"; return 1; }
  local -a tokens
  IFS=, read -r -a tokens <<< "$spec" || return 1
  for token in "${tokens[@]}"; do
    n=$((n + 1))
    if [[ "$token" =~ ^([0-9]+)([-:])([0-9]+)$ ]]; then
      start=$(normalize_port "${BASH_REMATCH[1]}") || { die "范围「$token」的起始端口无效（完整输入：$spec）"; return 1; }
      end=$(normalize_port "${BASH_REMATCH[3]}") || { die "范围「$token」的结束端口无效（完整输入：$spec）"; return 1; }
    else
      start=$(normalize_port "$token") || { die "第 $n 段「$token」不是有效端口（完整输入：$spec）"; return 1; }
      end="$start"
    fi
    (( start <= end )) || { die "端口范围写反了：$token（完整输入：$spec）"; return 1; }
    only="$start"
    result=$(jq -cn --argjson a "$result" --arg p "$start:$end" '$a + [$p]') || return 1
  done
  # Sort and merge overlapping/adjacent intervals without expanding individual ports.
  local merged
  merged=$(jq -c '[.[]|split(":")|map(tonumber)] | sort_by(.[0],.[1]) | reduce .[] as $x ([]; if length>0 and $x[0]<=.[-1][1]+1 then .[-1][1]=([.[-1][1],$x[1]]|max) else .+[$x] end) | if length>64 then error("HY2 supports at most 64 disjoint intervals") else . end' <<< "$result") || return 1
  HY2_INTERVALS_JSON=$merged
  result=$(jq -c 'map("\(.[0]):\(.[1])")' <<< "$merged") || return 1
  count=$(jq '[.[]|.[1]-.[0]+1]|add' <<< "$merged") || return 1
  only=$(jq '.[0][0]' <<< "$merged") || return 1
  HY2_PORTS_JSON="$result"
  HY2_PORT_COUNT="$count"
  HY2_SINGLE_PORT="$only"
}

validate_host() {
  # Unbracketed IPv6, IPv4, or DNS name; bracket only at URI rendering time.
  [[ "$1" =~ ^[a-zA-Z0-9_.:-]+$ && "$1" != -* ]] || { die "$2 无效：填 IP 或域名，不能有空格，IPv6 不加方括号"; return 1; }
}

validate_install_mode() {
  case "$1" in
    reality|hy2) ;;
    relay) die 'MODE=relay was renamed: use MODE=reality'; return 1 ;;
    ss|landing) die 'Shadowsocks mode was removed: use MODE=reality or MODE=hy2'; return 1 ;;
    *) die "Unknown MODE=$1; use reality or hy2"; return 1 ;;
  esac
}

init_settings() {
  MODE="${MODE:-reality}"
  validate_install_mode "$MODE" || return 1
  CORE_IMPL="${CORE_IMPL:-singbox}"
  case "$CORE_IMPL" in
    singbox|lean) ;;
    *) die "Unknown CORE_IMPL=$CORE_IMPL; use singbox or lean"; return 1 ;;
  esac
  HY2_CERT_MODE="${HY2_CERT_MODE:-self}"
  ACME_EMAIL="${ACME_EMAIL:-}"
  [[ -n "${SERVER_IP:-}" ]] || { die 'SERVER_IP is required in every mode'; return 1; }
  validate_host "$SERVER_IP" SERVER_IP || return 1
  CONFIG_DIR="${CONFIG_DIR:-/etc/sing-box}"
  CONFIG_FILE="${CONFIG_FILE:-$CONFIG_DIR/config.json}"
  LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0}"
  validate_host "$LISTEN_ADDR" LISTEN_ADDR || return 1
  NODE_NAME="${NODE_NAME:-$MODE-$(hostname)}"
  REALITY_DEST="${REALITY_DEST:-}"
  REALITY_SERVER_NAME="${REALITY_SERVER_NAME:-}"
  REALITY_DEST_CANDIDATES="${REALITY_DEST_CANDIDATES:-www.debian.org:443 www.postgresql.org:443 www.libreoffice.org:443}"
  if [[ "$MODE" != hy2 ]]; then
    ACTUAL_LISTEN_PORT=$(normalize_port "${ACTUAL_LISTEN_PORT:-}") || return 1
    LISTEN_PORT=$(normalize_port "${LISTEN_PORT:-}") || return 1
  fi
  if [[ "$MODE" == hy2 ]]; then
    HY2_LISTEN_PORT=$(normalize_port "${HY2_LISTEN_PORT:-${ACTUAL_LISTEN_PORT:-}}") || return 1
    HY2_SERVER_PORTS="${HY2_SERVER_PORTS:-$HY2_LISTEN_PORT}"
    normalize_hy2_ports "$HY2_SERVER_PORTS" || return 1
    HY2_PORT_HOPPING_MODE=${HY2_PORT_HOPPING_MODE:-external}
    case "$HY2_PORT_HOPPING_MODE" in local|external) ;; *) die 'HY2_PORT_HOPPING_MODE must be local or external'; return 1 ;; esac
    HY2_OBFS="${HY2_OBFS:-gecko}"
    case "$HY2_OBFS" in gecko|none|salamander) ;; *) die 'HY2_OBFS must be gecko, none, or salamander'; return 1 ;; esac
    HY2_SNI="${HY2_SNI:-hy2.local}"
    [[ "$HY2_SNI" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || { die 'HY2_SNI must be a DNS name without whitespace'; return 1; }
    # Fixed page served to unauthenticated HTTP/3 requests; no upstream relay, so nothing is fetched on a prober's behalf.
    HY2_MASQUERADE_HTML="${HY2_MASQUERADE_HTML:-<!doctype html><html><head><meta charset=utf-8><title>Welcome</title></head><body><h1>Welcome</h1></body></html>}"
    [[ -n "$HY2_MASQUERADE_HTML" ]] || { die 'HY2_MASQUERADE_HTML must not be empty'; return 1; }
    case "$HY2_CERT_MODE" in self|le) ;; *) die 'HY2_CERT_MODE must be self or le'; return 1 ;; esac
    if [[ "$CORE_IMPL" == lean && "$HY2_CERT_MODE" != le ]]; then
      die 'CORE_IMPL=lean serves HY2 with standalone Hysteria, which needs HY2_CERT_MODE=le (own domain + Cloudflare token)'; return 1
    fi
    if [[ "$HY2_CERT_MODE" == le ]]; then
      [[ "$HY2_SNI" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && "$HY2_SNI" != *.local ]] || { die 'HY2_CERT_MODE=le needs a real domain as HY2_SNI'; return 1; }
      [[ "$ACME_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { die 'HY2_CERT_MODE=le needs ACME_EMAIL'; return 1; }
    fi
    HY2_HOP_INTERVAL="${HY2_HOP_INTERVAL:-30s}"
    # Exact duration validity and >0 are checked below by sing-box.
    [[ "$HY2_HOP_INTERVAL" =~ ^[0-9a-z.µμ]+$ && "$HY2_HOP_INTERVAL" =~ [1-9] ]] || { die 'HY2_HOP_INTERVAL must be a positive duration, e.g. 30s'; return 1; }
  fi
  BIN="${BIN:-$(command -v sing-box || true)}"
  # Generated client profiles use 1.12+ DNS/route syntax.
  MIN_CORE_VERSION="${MIN_CORE_VERSION:-1.12.0}"
  [[ "$MIN_CORE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { die 'MIN_CORE_VERSION must look like 1.12.0'; return 1; }
  SSH_DIR="${SSH_DIR:-/root/.ssh}"
}

install_packages() {
  # Package hooks may start daemons. Keep the installer lock out of their children.
  if _cmd apk; then apk add "$@" 8>&-
  elif _cmd apt-get; then apt-get update 8>&- && DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" 8>&-
  elif _cmd dnf; then dnf install -y "$@" 8>&-
  elif _cmd yum; then yum install -y "$@" 8>&-
  elif _cmd zypper; then zypper --non-interactive install "$@" 8>&-
  elif _cmd pacman; then pacman -Sy --noconfirm "$@" 8>&-
  else die "Install required packages manually: $*"; fi
}

robust_download() {
  local url="$1" out="$2" attempt
  for attempt in 1 2 3 4 5; do
    if curl -fL -C - --retry 3 --retry-delay 2 --connect-timeout 20 -o "$out" "$url"; then return 0; fi
    _warn2 "下载中断，重试 $attempt/5"
    sleep 2
  done
  return 1
}

core_version_ge() {
  # True when version $1 >= $2 (numeric X.Y.Z comparison; suffixes ignored).
  awk -v a="$1" -v b="$2" 'BEGIN{
    split(a,x,"."); split(b,y,".");
    for (i=1;i<=3;i++) { if ((x[i]+0) > (y[i]+0)) exit 0; if ((x[i]+0) < (y[i]+0)) exit 1 }
    exit 0 }'
}

latest_core_version() {
  local v url prefix='https://github.com/SagerNet/sing-box/releases/tag/v'
  # Unauthenticated API on a shared/NAT address is easily rate limited.
  v=$(curl -fsSL --connect-timeout 10 -m 20 https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null |
        jq -er '.tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | ltrimstr("v")' 2>/dev/null) &&
    { printf '%s\n' "$v"; return 0; }
  # Follow the public release page and accept only a stable tag from this repository.
  url=$(curl -fsSLI --proto '=https' --proto-redir '=https' --connect-timeout 10 -m 20 -o /dev/null -w '%{url_effective}' \
    https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null) || return 1
  [[ "$url" == "$prefix"* ]] || return 1
  v=${url#"$prefix"}
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "$v"
}

required_core_version() {
  if [[ "$MODE" == hy2 ]] && [[ "$HY2_OBFS" == gecko ]] && ! core_version_ge "$MIN_CORE_VERSION" 1.14.0; then
    printf '%s\n' '1.14.0'
  else
    printf '%s\n' "$MIN_CORE_VERSION"
  fi
}

read_core_version() {
  local output
  output=$("$1" version) || return 1
  awk '/^sing-box version/ {print $3; found=1; exit} END {if (!found) exit 1}' <<< "$output"
}


core_asset_digest() {
  # Published SHA-256 of one release asset, or failure when the asset has none.
  local version="$1" asset="$2"
  curl -fsSL --connect-timeout 10 -m 30 \
    "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v$version" 2>/dev/null |
    jq -er --arg name "$asset" \
      '[.assets[] | select(.name==$name) | .digest | select(type=="string" and test("^sha256:[0-9a-f]{64}$"))][0] | ltrimstr("sha256:")'
}

lowmem_cgroup_guard() {
  # A cgroup whose memory.max is smaller than the core binary has no room for
  # the page cache the extraction creates. Left alone, the kernel meets the
  # limit through the OOM killer before it evicts that cache; lowering
  # memory.high makes it reclaim first and throttle the writer instead.
  # Idempotent: a second call must not record the already-lowered value as the
  # original, or the release would restore the wrong limit.
  if [[ "${LOWMEM_GUARD_ACTIVE:-0}" == 1 ]]; then return 0; fi
  LOWMEM_CGROUP=''
  LOWMEM_HIGH_SAVED=''
  LOWMEM_GUARD_ACTIVE=0
  [[ -r /sys/fs/cgroup/memory.max && -w /sys/fs/cgroup/memory.high ]] || return 0
  local max humans
  max=$(cat /sys/fs/cgroup/memory.max 2>/dev/null) || return 0
  [[ "$max" =~ ^[0-9]+$ ]] || return 0
  (( max <= 134217728 )) || return 0
  humans=$(( max / 1048576 ))
  LOWMEM_HIGH_SAVED=$(cat /sys/fs/cgroup/memory.high 2>/dev/null) || LOWMEM_HIGH_SAVED=''
  [[ -n "$LOWMEM_HIGH_SAVED" ]] || LOWMEM_HIGH_SAVED='max'
  if printf '%s\n' "$(( max * 3 / 4 ))" > /sys/fs/cgroup/memory.high 2>/dev/null; then
    LOWMEM_CGROUP=/sys/fs/cgroup
    LOWMEM_GUARD_ACTIVE=1
    _info2 "cgroup 上限 ${humans} MB：安装期间把 memory.high 降到 $(( max * 3 / 4 / 1048576 )) MB，让内核先回收页缓存而不是杀进程。"
  fi
  return 0
}

lowmem_guard_release() {
  [[ "${LOWMEM_GUARD_ACTIVE:-0}" == 1 && -n "${LOWMEM_HIGH_SAVED:-}" ]] || return 0
  printf '%s\n' "$LOWMEM_HIGH_SAVED" > /sys/fs/cgroup/memory.high 2>/dev/null || true
  LOWMEM_GUARD_ACTIVE=0
  return 0
}

lowmem_reclaim() {
  # Drop the page cache this write has accumulated so far. Without it the file
  # pages alone can fill the whole cgroup long before the copy finishes.
  [[ -n "${LOWMEM_CGROUP:-}" && -w "$LOWMEM_CGROUP/memory.reclaim" ]] || return 0
  # Use cached-file usage as the reclaim amount; memory.reclaim does NOT select
  # only file pages and may also reclaim anonymous memory when swap is available.
  local filebytes
  filebytes=$(awk '$1=="file" {print $2; exit}' "$LOWMEM_CGROUP/memory.stat" 2>/dev/null) || return 0
  [[ "$filebytes" =~ ^[0-9]+$ ]] && (( filebytes > 1048576 )) || return 0
  printf '%s\n' "$filebytes" > "$LOWMEM_CGROUP/memory.reclaim" 2>/dev/null || true
  return 0
}

write_bounded() {
  # Copy stdin to $1 in 1 MB append steps, flushing every step to disk.
  # A single 93 MB write leaves tens of megabytes dirty; on a cgroup with
  # memory.max=64M the OOM killer takes the pipeline long before writeback
  # drains it, and the whole install dies with it.
  local out="$1" prev cur last=0
  local -a opts=()
  local flush_separately=1
  : >> "$out" || return 1
  prev=$(stat -c %s "$out") || return 1
  # Probe against the real output fd; /dev/null cannot be fsynced.
  if dd if=/dev/null bs=1M count=0 conv=fsync >> "$out" 2>/dev/null; then
    opts+=(conv=fsync)
    flush_separately=0
  fi
  if dd if=/dev/null bs=1M count=0 iflag=fullblock >> "$out" 2>/dev/null; then
    opts+=(iflag=fullblock)
  fi
  while :; do
    dd bs=1M count=1 "${opts[@]}" >> "$out" 2>/dev/null || { die "Could not write or sync $out"; return 1; }
    cur=$(stat -c %s "$out") || return 1
    [[ "$cur" -gt "$prev" ]] || break
    if (( flush_separately )); then sync "$out" || return 1; fi
    prev=$cur
    if (( cur - last >= 8388608 )); then lowmem_reclaim || return 1; last=$cur; fi
  done
}

stream_core_asset() {
  # $1 version, $2 asset name, $3 expected archive sha256, $4 output binary path.
  #
  # One streaming pass: download, verify, unpack. The archive never reaches the
  # disk, and only the one archive member we need is written to stdout. The old
  # download-then-extract path kept a 31 MB archive and a 89 MB binary at once,
  # which is far past what a 64 MB cgroup can hold.
  local version="$1" asset="$2" digest="$3" out="$4"
  local member="${asset%.tar.gz}/sing-box" fifo="$CORE_STAGE_DIR/hash.fifo" actual='' pid='' rc=1
  rm -f -- "$fifo" "$CORE_STAGE_DIR/hash.out" "$out" || return 1
  mkfifo -m 600 "$fifo" || return 1
  : > "$out" || return 1
  # The hasher runs beside the pipeline, so the archive is verified without being stored.
  (exec 8>&-; exec sha256sum < "$fifo" > "$CORE_STAGE_DIR/hash.out") & pid=$!
  if curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 \
       --connect-timeout 20 -m 1800 -o - \
       "https://github.com/SagerNet/sing-box/releases/download/v$version/$asset" 2>/dev/null |
     tee "$fifo" |
     gzip -dc |
     tar -xO -f - "$member" |
     write_bounded "$out"; then
    rc=0
  fi
  if (( rc != 0 )); then kill "$pid" 2>/dev/null || true; fi
  wait "$pid" 2>/dev/null || rc=1
  # sha256sum prints "<hash>  -"; the second name takes the rest of the line.
  if [[ -r "$CORE_STAGE_DIR/hash.out" ]]; then read -r actual _ < "$CORE_STAGE_DIR/hash.out" || actual=''; fi
  rm -f -- "$fifo" "$CORE_STAGE_DIR/hash.out"
  # Nothing here is executable until the digest matches.
  if [[ "$rc" != 0 ]]; then rm -f -- "$out"; return 1; fi
  if [[ "$actual" != "$digest" ]]; then
    rm -f -- "$out"
    die "sing-box SHA-256 verification failed for $asset"
    return 1
  fi
  chmod 755 "$out" || return 1
}

core_stage_root() {
  # Verify both the preferred directory and the fallback, including root mounts.
  local dir fs
  for dir in /var/tmp /root; do
    fs=$(filesystem_type_for_path "$dir" 2>/dev/null) || continue
    case "$fs" in tmpfs|ramfs|rootfs|devtmpfs) continue ;; esac
    printf '%s\n' "$dir"
    return 0
  done
  die '未找到可确认的磁盘暂存目录；拒绝把核心二进制解压到内存盘。'
  return 1
}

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

# Module: 20_singbox_core.sh — sing-box binary staging, Reality target probing & credentials
# Reads: BIN, CORE_STAGE_DIR, INSTALL_LIVE_BIN, REALITY_DEST, REALITY_DEST_CANDIDATES, REALITY_SERVER_NAME
# Writes: BIN, CORE_STAGE_DIR, REALITY_DEST_HOST, REALITY_DEST_PORT, REALITY_SERVER_NAME, PRIVATE_KEY, PUBLIC_KEY, SHORT_ID
# Provides: stage_singbox, install_staged_singbox, reality_dest_probe, select_reality_dest, generate_credentials

stage_singbox() {
  local need arch version tarball binfile have stage_root
  _cmd sha256sum || install_packages coreutils || { die 'sha256sum is required to verify sing-box downloads'; return 1; }
  need=$(required_core_version) || return 1
  if [[ -n "${BIN:-}" ]]; then
    have=$(read_core_version "$BIN" 2>/dev/null) || have=''
    if [[ "$have" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] && core_version_ge "$have" "$need"; then
      _ok2 "使用已安装的核心 $have 进行配置检查（最低要求 $need）"
      return 0
    fi
    _info2 "Installed core ${have:-unknown} does not meet minimum $need for this selection; staging a current build."
  fi
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;;
    i?86) arch=386 ;; armv7l|armv6l|armhf) arch=armv7 ;;
    riscv64|s390x) arch=$(uname -m) ;; *) die 'Unsupported architecture'; return 1 ;;
  esac
  version=$(latest_core_version) || { die 'Cannot determine the latest sing-box release (network failure or GitHub API rate limit); retry later'; return 1; }
  core_version_ge "$version" "$need" || { die "Latest release $version is below the required core version $need"; return 1; }
  stage_root=$(core_stage_root) || return 1
  mkdir -p "$stage_root" || return 1
  CORE_STAGE_DIR=$(mktemp -d "$stage_root/singbox-install.XXXXXX") || return 1
  _info2 "正在流式下载 sing-box $version ($arch)：存档将在一次传输中完成验证和解压"
  local asset digest staged=1
  for asset in "sing-box-$version-linux-$arch-musl.tar.gz" "sing-box-$version-linux-$arch.tar.gz"; do
    digest=$(core_asset_digest "$version" "$asset") || { _info2 "No published digest for $asset; trying the next build."; continue; }
    if stream_core_asset "$version" "$asset" "$digest" "$CORE_STAGE_DIR/sing-box"; then staged=0; break; fi
    _warn2 "Streaming $asset failed; trying the next build."
  done
  if [[ "$staged" != 0 ]]; then die "Could not download and verify sing-box $version for $arch"; return 1; fi
  if ! have=$(read_core_version "$CORE_STAGE_DIR/sing-box") ||
    [[ ! "$have" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || ! core_version_ge "$have" "$need"; then
    die "Downloaded core is unusable or below the required version $need"; return 1
  fi
  BIN="$CORE_STAGE_DIR/sing-box"
}

install_staged_singbox() {
  [[ -n "${CORE_STAGE_DIR:-}" ]] || return 0
  local destination=/usr/local/bin/sing-box staged_binary
  mkdir -p /usr/local/bin || return 1
  # Same filesystem: rename the verified binary instead of copying 89 MB again,
  # which would repeat the whole write-burst this container cannot survive.
  if [[ -f "$BIN" && "$(stat -c %d /usr/local/bin 2>/dev/null)" == "$(stat -c %d "${BIN%/*}" 2>/dev/null)" ]]; then
    chmod 755 "$BIN" || return 1
    if ! backup_install_path "$destination" link || ! mv -fT -- "$BIN" "$destination"; then
      return 1
    fi
  else
    staged_binary=$(mktemp /usr/local/bin/.sing-box.XXXXXX) || return 1
    # Verify the new binary and back up the old one before replacing it by rename.
    if ! install -m 755 "$BIN" "$staged_binary" ||
       ! cmp -s "$BIN" "$staged_binary" ||
       ! backup_install_path "$destination" link ||
       ! mv -fT -- "$staged_binary" "$destination"; then
      rm -f -- "$staged_binary"
      return 1
    fi
  fi
  BIN="$destination"
  INSTALL_LIVE_BIN="$destination"
}

reality_dest_probe() {
  local host="${1%:*}" port="${1##*:}" line
  local -a opts=(--tlsv1.3 --tls-max 1.3)
  if curl --http2 -V >/dev/null 2>&1; then opts+=(--http2); fi
  line=$(curl -sI "${opts[@]}" --connect-timeout 4 -m 8 "https://$host:$port/" 2>/dev/null) || return 1
  [[ "$line" == HTTP/* ]]
}

select_reality_dest() {
  local cand host port
  if [[ -z "$REALITY_DEST" && -n "$REALITY_SERVER_NAME" ]]; then REALITY_DEST="$REALITY_SERVER_NAME:443"; fi
  if [[ -z "$REALITY_DEST" ]]; then
    for cand in $REALITY_DEST_CANDIDATES; do
      [[ "$cand" == *:* ]] || cand="$cand:443"
      if reality_dest_probe "$cand"; then REALITY_DEST="$cand"; break; fi
    done
    [[ -n "$REALITY_DEST" ]] || { die 'No reachable TLS 1.3 Reality target; set REALITY_DEST explicitly'; return 1; }
  else
    [[ "$REALITY_DEST" == *:* ]] || REALITY_DEST="$REALITY_DEST:443"
    reality_dest_probe "$REALITY_DEST" || _warn2 "Target probe failed for explicit REALITY_DEST=$REALITY_DEST; handshake self-check must still pass."
  fi
  host="${REALITY_DEST%:*}"; host="${host#[}"; host="${host%]}"
  validate_host "$host" REALITY_DEST || return 1
  port=$(normalize_port "${REALITY_DEST##*:}") || return 1
  REALITY_DEST_HOST="$host"; REALITY_DEST_PORT="$port"
  REALITY_SERVER_NAME="${REALITY_SERVER_NAME:-$host}"
  validate_host "$REALITY_SERVER_NAME" REALITY_SERVER_NAME || return 1
}

generate_credentials() {
  local keys
  keys=$("$BIN" generate reality-keypair) || return 1
  PRIVATE_KEY=$(printf '%s\n' "$keys" | awk '/^PrivateKey:/{print $2}')
  PUBLIC_KEY=$(printf '%s\n' "$keys" | awk '/^PublicKey:/{print $2}')
  [[ -n "$PRIVATE_KEY" && -n "$PUBLIC_KEY" ]] || { die 'Cannot parse Reality keypair'; return 1; }
  UUID=$("$BIN" generate uuid) || return 1
  SHORT_ID=$("$BIN" generate rand 8 --hex) || return 1
}

# Module: 25_tls_acme.sh — TLS pair validation, acme.sh Cloudflare DNS-01 & HY2 certificates
# Reads: BIN, WORK_DIR, CONFIG_DIR, HY2_CERT_MODE, HY2_SNI, ACME_EMAIL
# Writes: HY2_CERT, HY2_KEY, HY2_PASSWORD, HY2_OBFS_PASSWORD, ACMESH_BIN, ACMESH_HOME, ACME_RELOAD_HOOK
# Provides: cert_matches_sni, valid_tls_pair, install_acme_tools, install_cert_reload_hook, ensure_crond, install_le_renewal, prepare_le_tls, prepare_hy2_tls, generate_hy2_credentials

cert_matches_sni() {
  # sing-box emits a self-signed leaf, which can never pass `openssl verify`;
  # match the requested name against SAN (preferred) or the subject CN instead.
  # No `grep -q` at the end of a pipeline: under pipefail an early grep exit can
  # surface as SIGPIPE (141) in an upstream command and turn a match into a failure.
  local cert="$1" sans
  if sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null) && [[ -n "$sans" ]]; then
    printf '%s\n' "$sans" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -xF "DNS:$HY2_SNI" >/dev/null
    return $?
  fi
  # OpenSSL < 1.1.1 has no -ext; fall back to an exact commonName match.
  openssl x509 -in "$cert" -noout -subject -nameopt multiline 2>/dev/null |
    sed -n 's/^[[:space:]]*commonName[[:space:]]*=[[:space:]]*//p' | grep -xF "$HY2_SNI" >/dev/null
}

valid_tls_pair() {
  local cert="$1" key="$2"
  [[ -s "$cert" && -s "$key" ]] || return 1
  openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  cert_matches_sni "$cert" || return 1
  cmp -s <(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null) <(openssl pkey -in "$key" -pubout 2>/dev/null) || return 1
  openssl pkey -in "$key" -noout >/dev/null 2>&1
}

install_acme_tools() {
  # acme.sh is a pure shell client (curl + openssl): a few MB of RAM, unlike Python certbot
  # which gets OOM-killed on 128 MB machines. Installed once under $ACMESH_HOME.
  ACMESH_HOME="${ACMESH_HOME:-/root/.acme.sh}"
  ACMESH_BIN="$ACMESH_HOME/acme.sh"
  ACME_RELOAD_HOOK=/usr/local/libexec/vps-network-tools/reload-sing-box.sh
  local dir url sha
  _cmd openssl || { install_packages openssl || { die 'openssl is required for acme.sh'; return 1; }; }
  _cmd tar || { install_packages tar || { die 'tar is required for acme.sh'; return 1; }; }
  _cmd sha256sum || { die 'sha256sum is required to verify acme.sh'; return 1; }
  [[ -x "$ACMESH_BIN" ]] && return 0
  dir=$(mktemp -d "$WORK_DIR/acme-src.XXXXXX") || return 1
  # Pin a tagged release and verify its archive before extracting or executing it.
  # If overriding the URL, an explicit matching ACME_SH_SHA256 is also required.
  if [[ -n "${ACME_SH_URL:-}" ]]; then
    url=$ACME_SH_URL
    sha="${ACME_SH_SHA256:-}"
    [[ "$sha" =~ ^[0-9a-fA-F]{64}$ ]] || { die 'Custom ACME_SH_URL requires a 64-character ACME_SH_SHA256'; return 1; }
  else
    url='https://github.com/acmesh-official/acme.sh/archive/refs/tags/3.1.7.tar.gz'
    sha='1b674f31aab8844e0ed770d4a5907a777d259f58b476c5f9334cc846832081e7'
  fi
  robust_download "$url" "$dir/acme.tar.gz" || { die 'Cannot download acme.sh'; return 1; }
  (set -o pipefail; printf '%s  %s\n' "$sha" "$dir/acme.tar.gz" | sha256sum -c - >/dev/null) || { die 'acme.sh SHA-256 verification failed'; return 1; }
  tar -xzf "$dir/acme.tar.gz" -C "$dir" --strip-components=1 || { die 'Cannot unpack acme.sh'; return 1; }
  # Our own timer/cron entry handles renewal, so acme.sh must not touch crontab or shell profiles.
  (cd "$dir" && sh ./acme.sh --install --home "$ACMESH_HOME" --nocron --noprofile --accountemail "$ACME_EMAIL" 8>&-) || { die 'acme.sh installation failed'; return 1; }
  [[ -x "$ACMESH_BIN" ]] || { die 'acme.sh was not installed'; return 1; }
}

install_cert_reload_hook() {
  # Run by acme.sh after every install/renewal. Restarts sing-box only if it is already running,
  # and never fails, so the very first issuance (service not created yet) is not aborted.
  install -d -m 755 /usr/local/libexec/vps-network-tools || return 1
  cat > "$ACME_RELOAD_HOOK" <<'EOF'
#!/bin/sh
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl is-active --quiet sing-box && systemctl restart sing-box
elif command -v rc-service >/dev/null 2>&1; then
  rc-service sing-box status >/dev/null 2>&1 && rc-service sing-box restart
fi
exit 0
EOF
  chmod 755 "$ACME_RELOAD_HOOK"
}

ensure_crond() {
  # Alpine's crond is not enabled on every image; log rotation and renewal both need it.
  # Minimal NAT containers can lack the stock crond service or its syslog/hostname dependencies,
  # so fall back to a tiny dependency-free OpenRC service around the busybox crond applet.
  _cmd apk || return 0
  local crond_bin
  if _cmd rc-service && [[ -x /etc/init.d/crond ]]; then
    if rc-service crond status >/dev/null 2>&1 || rc-service crond start 8>&- >/dev/null 2>&1; then
      rc-update add crond default >/dev/null 2>&1 || true
      return 0
    fi
    # The stock service cannot start here; do not leave it failing at every boot.
    rc-update del crond default >/dev/null 2>&1 || true
  fi
  crond_bin=$(command -v crond) || { _warn2 'crond is unavailable; certificate renewal and log rotation will not run automatically.'; return 0; }
  if _cmd rc-service && _cmd rc-update; then
    cat > /etc/init.d/crond-standalone <<EOF
#!/sbin/openrc-run
description="busybox crond without syslog/hostname dependencies"
command="$crond_bin"
command_args="-f -L /dev/null"
command_background="yes"
pidfile="/run/crond-standalone.pid"
depend() { :; }
EOF
    chmod 755 /etc/init.d/crond-standalone
    rc-update add crond-standalone default >/dev/null 2>&1 || true
    rc-service crond-standalone status >/dev/null 2>&1 || rc-service crond-standalone start 8>&- ||
      _warn2 '无法启动 crond；计划任务将不会运行'
  else
    pidof crond >/dev/null 2>&1 || "$crond_bin" -b -L /dev/null 8>&- || true
    _warn2 '没有 OpenRC；crond 已启动但重启后不会自动运行'
  fi
}

install_le_renewal() {
  # acme.sh --cron renews only certificates that are due and runs the saved reload hook.
  # systemd hosts get a timer (no cron daemon needed); Alpine/others get a daily cron job.
  if _cmd systemctl && [[ -d /run/systemd/system ]]; then
    cat > /etc/systemd/system/sing-box-acme-renew.service <<EOF || return 1
[Unit]
Description=Renew Let's Encrypt certificate for sing-box
After=network-online.target
[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=$ACMESH_BIN --cron --home $ACMESH_HOME
EOF
    cat > /etc/systemd/system/sing-box-acme-renew.timer <<'EOF' || return 1
[Unit]
Description=Daily sing-box certificate renewal check
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now sing-box-acme-renew.timer || return 1
  elif _cmd apk; then
    mkdir -p /etc/periodic/daily || return 1
    printf '#!/bin/sh\nHOME=/root %s --cron --home %s >/dev/null 2>&1\n' "$ACMESH_BIN" "$ACMESH_HOME" > /etc/periodic/daily/acme-renew || return 1
    chmod 755 /etc/periodic/daily/acme-renew || return 1
    ensure_crond
  else
    printf '17 3 * * * root HOME=/root %s --cron --home %s >/dev/null 2>&1\n' "$ACMESH_BIN" "$ACMESH_HOME" > /etc/cron.d/sing-box-acme || return 1
  fi
}

prepare_le_tls() {
  # Let's Encrypt through Cloudflare DNS-01 (acme.sh dns_cf): no port 80 needed.
  # The installer saves the wizard's token to /root/.secrets/cloudflare.ini under the installer lock.
  local live="$CONFIG_DIR/le/$HY2_SNI" token rc=0
  install_acme_tools || return 1
  install_cert_reload_hook || return 1
  if ! valid_tls_pair "$live/fullchain.pem" "$live/privkey.pem"; then
    token=$(sed -n 's/^dns_cloudflare_api_token[[:space:]]*=[[:space:]]*//p' /root/.secrets/cloudflare.ini 2>/dev/null | head -n 1)
    [[ -n "$token" ]] || { die 'Cloudflare token missing in /root/.secrets/cloudflare.ini'; return 1; }
    # Token goes through the environment, never argv. acme.sh defaults to ZeroSSL, so name the CA.
    CF_Token="$token" "$ACMESH_BIN" --home "$ACMESH_HOME" --issue --server letsencrypt --dns dns_cf \
      -d "$HY2_SNI" --keylength ec-256 --dnssleep 30 --accountemail "$ACME_EMAIL" 8>&- || rc=$?
    unset token
    # Exit status 2 means a still-valid certificate exists and issuing was skipped.
    [[ "$rc" == 0 || "$rc" == 2 ]] || { die "Let's Encrypt issuance failed for $HY2_SNI; check the acme.sh output above"; return 1; }
    install -d -m 700 "$CONFIG_DIR/le" "$live" || return 1
    "$ACMESH_BIN" --home "$ACMESH_HOME" --install-cert -d "$HY2_SNI" --ecc \
      --fullchain-file "$live/fullchain.pem" --key-file "$live/privkey.pem" --reloadcmd "$ACME_RELOAD_HOOK" 8>&- || { die 'acme.sh could not install the certificate'; return 1; }
    chmod 600 "$live/privkey.pem" || true
  fi
  valid_tls_pair "$live/fullchain.pem" "$live/privkey.pem" || { die "Let's Encrypt certificate for $HY2_SNI is not usable"; return 1; }
  install_le_renewal || _warn2 '自动续期无法完全配置；请手动运行 acme.sh --cron'
  HY2_CERT="$live/fullchain.pem"; HY2_KEY="$live/privkey.pem"
  _ok2 "Using Let's Encrypt certificate for $HY2_SNI."
}

prepare_hy2_tls() {
  if [[ "$HY2_CERT_MODE" == le ]]; then prepare_le_tls; return; fi
  # Separate installer-owned directories; never overwrite unrelated certificates.
  local id base fresh pem
  id=$(printf '%s' "$HY2_SNI" | cksum | awk '{print $1}')
  base="$CONFIG_DIR/hy2-tls/$id"
  mkdir -p "$CONFIG_DIR/hy2-tls"
  chmod 700 "$CONFIG_DIR/hy2-tls"
  if valid_tls_pair "$base/cert.pem" "$base/key.pem"; then
    HY2_CERT="$base/cert.pem"; HY2_KEY="$base/key.pem"
    chmod 700 "$base"; chmod 600 "$HY2_CERT" "$HY2_KEY"
    _info2 '经过有效期、主机名、证书链和密钥匹配检查后，重用 TLS 密钥对'
    return 0
  fi
  fresh=$(mktemp -d "$CONFIG_DIR/hy2-tls/$id.new.XXXXXX") || return 1
  chmod 700 "$fresh"
  pem=$("$BIN" generate tls-keypair "$HY2_SNI" -m 36) || { rm -rf "$fresh"; return 1; }
  # Accept optional labels/CRLF but only complete, single PEM blocks.
  printf '%s\n' "$pem" | tr -d '\r' | awk '
    /^-----BEGIN CERTIFICATE-----$/ {n++; copying=1}
    copying {print}
    /^-----END CERTIFICATE-----$/ {copying=0; ends++}
    END {if (n!=1 || ends!=1 || copying) exit 1}
  ' > "$fresh/cert.pem" || { rm -rf "$fresh"; return 1; }
  printf '%s\n' "$pem" | tr -d '\r' | awk '
    /^-----BEGIN (RSA |EC )?PRIVATE KEY-----$/ {n++; copying=1}
    copying {print}
    /^-----END (RSA |EC )?PRIVATE KEY-----$/ {copying=0; ends++}
    END {if (n!=1 || ends!=1 || copying) exit 1}
  ' > "$fresh/key.pem" || { rm -rf "$fresh"; return 1; }
  chmod 600 "$fresh/cert.pem" "$fresh/key.pem"
  valid_tls_pair "$fresh/cert.pem" "$fresh/key.pem" || { rm -rf "$fresh"; die 'Generated TLS pair failed OpenSSL checks'; return 1; }
  # Keep exactly one previous pair for inspection; each regeneration replaces it.
  rm -rf "$base.prev"
  if [[ -e "$base" ]]; then mv "$base" "$base.prev"; fi
  mv "$fresh" "$base"
  HY2_CERT="$base/cert.pem"; HY2_KEY="$base/key.pem"
}

generate_hy2_credentials() {
  HY2_PASSWORD="${HY2_PASSWORD:-$("$BIN" generate rand 32 --hex)}"
  HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-$("$BIN" generate rand 32 --hex)}"
  [[ -n "$HY2_PASSWORD" && -n "$HY2_OBFS_PASSWORD" ]] || return 1
  prepare_hy2_tls
}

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

# Module: 35_firewall_logrotate.sh — ufw/firewalld rules, rollback & logrotate setup
# Reads: MODE, ACTUAL_LISTEN_PORT, HY2_LISTEN_PORT, CONFIG_FILE, WORK_DIR, LOW_MEMORY
# Writes: INSTALL_UFW_COMMENT, INSTALL_UFW_PORTS, INSTALL_FIREWALL_ZONE, INSTALL_FIREWALL_RUNTIME, INSTALL_FIREWALL_PERMANENT
# Provides: ufw_*, add_ufw_port, add_firewalld_port, rollback_firewall, check_and_open_firewall, log_path_is_disk_backed, installer_logrotate_file_owned, setup_logrotate

ufw_added_rules() {
  local report header line
  report=$(LC_ALL=C LANGUAGE=C ufw show added) || return 1
  header=${report%%$'\n'*}
  [[ "$header" == "Added user rules (see 'ufw status' for running firewall):" ]] || return 1
  while IFS= read -r line; do
    case "$line" in
      ''|'(None)'|'ufw '*) ;;
      *) return 1 ;;
    esac
  done <<< "${report#*"$header"}"
  printf '%s\n' "$report"
}

ufw_port_pattern() {
  local rule="$1" port="${1%/*}" protocol="${1#*/}" space='[[:blank:]]+' any_address='(any|0[.]0[.]0[.]0/0|::/0)'
  printf '%s\n' "($rule|((from${space}$any_address${space})?to${space}$any_address${space}port${space}$port${space}proto${space}$protocol))"
}

ufw_owned_allow() {
  local report="$1" rule="$2" tag="$3" line body comment port_pattern expected found=1
  local comment_pattern='^(.+)[[:blank:]]+comment[[:blank:]]+(.*)$'
  port_pattern=$(ufw_port_pattern "$rule")
  expected="^ufw[[:blank:]]+allow([[:blank:]]+in)?[[:blank:]]+${port_pattern}[[:blank:]]*$"
  while IFS= read -r line; do
    if [[ "$line" =~ $comment_pattern ]]; then
      body=${BASH_REMATCH[1]}
      comment=${BASH_REMATCH[2]}
      comment=${comment%"${comment##*[![:blank:]]}"}
      case "$comment" in
        "'$tag'"|"\"$tag\""|"$tag")
          if [[ ! "$body" =~ $expected ]]; then return 2; fi
          found=0 ;;
      esac
    elif [[ "$line" == *"$tag"* ]]; then
      # Unknown display format. Substrings can flag uncertainty but never authorize deletion.
      return 2
    fi
  done <<< "$report"
  return "$found"
}

add_ufw_port() {
  local rule="$1" existing tag port_pattern
  tag="$INSTALL_UFW_COMMENT $rule"
  if ! existing=$(ufw_added_rules); then
    _warn2 "无法确认 UFW 现有规则，跳过自动放行 $rule。请检查该端口的防火墙设置。"
    return 0
  fi
  # A tagged allow can replace the comment or action of a matching rule.
  port_pattern=$(ufw_port_pattern "$rule")
  if grep -Eq "^ufw[[:blank:]]+(deny|reject|limit)([[:blank:]]+in)?([[:blank:]]+log(-all)?)?[[:blank:]]+$port_pattern([[:blank:]]|$)" <<< "$existing"; then
    _warn2 "保留 UFW 对 $rule 的现有拒绝或限速规则，继续安装。该端口的外部连接仍受现有规则限制。"
    return 0
  fi
  if grep -Eq "^ufw[[:blank:]]+allow([[:blank:]]+in)?([[:blank:]]+log(-all)?)?[[:blank:]]+$port_pattern([[:blank:]]|$)" <<< "$existing"; then return 0; fi
  if ! LC_ALL=C LANGUAGE=C ufw --dry-run allow "$rule" comment "$tag" >/dev/null 2>&1; then
    _warn2 "当前 UFW 无法预检带注释的规则，跳过自动放行 $rule。请检查该端口的防火墙设置。"
    return 0
  fi
  INSTALL_UFW_PORTS+=("$rule")
  LC_ALL=C LANGUAGE=C ufw allow "$rule" comment "$tag" || return 1
  if ! existing=$(ufw_added_rules) || ! ufw_owned_allow "$existing" "$rule" "$tag"; then
    die "Could not verify the UFW allow rule for $rule (comment: $tag)"; return 1
  fi
}

add_firewalld_port() {
  local rule="$1" scope="$2" status=0
  local -a args=("--zone=$INSTALL_FIREWALL_ZONE")
  if [[ "$scope" == permanent ]]; then args+=(--permanent); fi
  firewall-cmd "${args[@]}" "--query-port=$rule" >/dev/null || status=$?
  case "$status" in
    0) return 0 ;;
    1) ;;
    *) return "$status" ;;
  esac
  if [[ "$scope" == permanent ]]; then INSTALL_FIREWALL_PERMANENT+=("$rule")
  else INSTALL_FIREWALL_RUNTIME+=("$rule"); fi
  firewall-cmd "${args[@]}" "--add-port=$rule"
}

rollback_firewall() {
  local rule existing tag match_status failed=0
  for rule in "${INSTALL_UFW_PORTS[@]}"; do
    tag="$INSTALL_UFW_COMMENT $rule"
    existing=$(ufw_added_rules) || { _warn2 "Could not verify UFW rollback for $rule ($tag)."; failed=1; continue; }
    match_status=0
    ufw_owned_allow "$existing" "$rule" "$tag" || match_status=$?
    if [[ "$match_status" == 1 ]]; then continue; fi
    if [[ "$match_status" != 0 ]]; then
      _warn2 "Could not identify the UFW allow rule for $rule ($tag). No rule was deleted for this port."
      failed=1
      continue
    fi
    if ! LC_ALL=C LANGUAGE=C ufw --force delete allow "$rule" comment "$tag"; then
      failed=1
      continue
    fi
    match_status=0
    if existing=$(ufw_added_rules); then
      ufw_owned_allow "$existing" "$rule" "$tag" || match_status=$?
    fi
    if [[ "$match_status" != 1 ]]; then
      _warn2 "Could not verify removal of the UFW rule for $rule ($tag)."
      failed=1
    fi
  done
  for rule in "${INSTALL_FIREWALL_RUNTIME[@]}"; do
    firewall-cmd "--zone=$INSTALL_FIREWALL_ZONE" "--remove-port=$rule" || failed=1
  done
  for rule in "${INSTALL_FIREWALL_PERMANENT[@]}"; do
    firewall-cmd "--zone=$INSTALL_FIREWALL_ZONE" --permanent "--remove-port=$rule" || failed=1
  done
  return "$failed"
}

check_and_open_firewall() {
  local rule status
  if _cmd ufw; then
    if status=$(LC_ALL=C LANGUAGE=C ufw status) && grep -Fxq 'Status: active' <<< "$status"; then
      INSTALL_UFW_COMMENT="sing-box installer ${WORK_DIR##*.}"
    elif ! grep -Fxq 'Status: inactive' <<< "$status"; then
      _warn2 '无法确认 UFW 的运行状态，跳过自动放行。请检查本机防火墙设置。'
    fi
  fi
  if _cmd firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    INSTALL_FIREWALL_ZONE=$(firewall-cmd --get-default-zone) || return 1
    [[ -n "$INSTALL_FIREWALL_ZONE" ]] || return 1
  fi
  case "$MODE" in
    reality) rule="$ACTUAL_LISTEN_PORT/tcp" ;;
    hy2)     rule="$HY2_LISTEN_PORT/udp" ;;
    *)       validate_install_mode "$MODE"; return 1 ;;
  esac
  if [[ -n "$INSTALL_UFW_COMMENT" ]]; then add_ufw_port "$rule" || return 1; fi
  if [[ -n "$INSTALL_FIREWALL_ZONE" ]]; then
    add_firewalld_port "$rule" permanent && add_firewalld_port "$rule" runtime || return 1
  fi
  _info2 '已检查所选内部监听端口的防火墙规则。云服务商安全组和 NAT 需要单独配置'
}

log_path_is_disk_backed() {
  local fs
  [[ "$1" == /* && "$1" != /dev/* && "$1" != *$'\n'* && "$1" != *'"'* && "$1" != *'\\'* ]] || return 1
  fs=$(filesystem_type_for_path "$1") || return 1
  case "$fs" in tmpfs|ramfs|rootfs|devtmpfs) return 1 ;; esac
}

installer_logrotate_file_owned() {
  [[ -f "$1" && ! -L "$1" ]] || return 1
  local content
  content=$(< "$1")
  [[ "$content" == '# install_reality managed logrotate'* ]] && return 0
  # Recognize only the exact former installer stanza; custom policies stay.
  [[ "$content" == $'/var/log/sing-box.log {\n    daily\n    rotate 3\n    compress\n    maxsize 10M\n    missingok\n    notifempty\n    copytruncate\n}' ]]
}

setup_logrotate() {
  # main installs the package before memory-sensitive core startup. No package
  # manager is invoked here, and only disk-backed, actually enabled logs count.
  local path name line script config output='' disabled=0 active=0 rotate=3 size=10M interval=daily
  local daily=/etc/logrotate.d/sing-box hourly=/etc/logrotate-sing-box.conf
  local -a paths=()
  if [[ -f "${CONFIG_FILE:-/etc/sing-box/config.json}" ]]; then
    path=$(jq -r 'if .log.disabled == true then empty else (.log.output // empty) end' "${CONFIG_FILE:-/etc/sing-box/config.json}") || return 1
    if [[ -n "$path" ]] && log_path_is_disk_backed "$path"; then paths+=("$path"); fi
  fi
  # The other lean protocol may retain its previous file logging policy.
  for name in xray hysteria; do
    script="/etc/init.d/$name"
    if [[ -r "$script" ]]; then
      while IFS= read -r line; do
        case "$line" in output_log=*)
          path="${line#output_log=}"; path="${path#\"}"; path="${path%\"}"
          if log_path_is_disk_backed "$path"; then paths+=("$path"); fi ;;
        esac
      done < "$script"
    fi
  done
  # Retire only our own hourly launcher when its standalone policy is retired.
  if (( ${#paths[@]} == 0 )) || [[ "${LOW_MEMORY:-0}" != 1 ]]; then
    for script in /etc/periodic/hourly/install-reality-logrotate /etc/cron.hourly/install-reality-logrotate; do
      if [[ -f "$script" && ! -L "$script" ]] && grep -qxF '# install_reality managed logrotate' "$script"; then
        backup_install_path "$script" && rm -f -- "$script" || return 1
      fi
    done
  fi
  # Never delete any log data. Retire only a recognized installer policy so
  # hourly and distro daily jobs cannot both process the same installer logs.
  if (( ${#paths[@]} == 0 )); then
    for config in "$daily" "$hourly"; do
      if installer_logrotate_file_owned "$config"; then backup_install_path "$config" && rm -f -- "$config" || return 1; fi
    done
    return 0
  fi
  if ! _cmd logrotate; then _warn2 'logrotate 不可用；请先安装依赖，跳过日志轮转配置。'; return 1; fi
  if [[ "${LOW_MEMORY:-0}" == 1 ]]; then rotate=1; size=1M; interval=hourly; config="$hourly"
  else config="$daily"; fi
  for path in "$daily" "$hourly"; do
    if [[ -e "$path" || -L "$path" ]]; then
      installer_logrotate_file_owned "$path" || { _warn2 "保留自定义轮转配置 $path；为避免重复调度，跳过自动配置。"; return 1; }
      backup_install_path "$path" || return 1
      if [[ "$path" != "$config" ]]; then rm -f -- "$path" || return 1; fi
    fi
  done
  mkdir -p /etc/logrotate.d || return 1
  backup_install_path "$config" || return 1
  {
    printf '# install_reality managed logrotate\n'
    printf '%s\n' "${paths[@]}" | sort -u | while IFS= read -r path; do
      printf '"%s" {\n    %s\n    rotate %s\n    compress\n    maxsize %s\n    missingok\n    notifempty\n    copytruncate\n}\n' "$path" "$interval" "$rotate" "$size"
    done
  } > "$config" || return 1
  if [[ "$interval" == hourly ]]; then
    # Outside logrotate.d: the distro daily job cannot also rotate these logs.
    if _cmd apk; then path=/etc/periodic/hourly/install-reality-logrotate
    else path=/etc/cron.hourly/install-reality-logrotate; fi
    mkdir -p "${path%/*}" || return 1
    if [[ -e "$path" || -L "$path" ]]; then
      if [[ -L "$path" ]] || ! grep -qxF '# install_reality managed logrotate' "$path"; then
        _warn2 "保留未知轮转调度文件 $path；请手动配置 hourly 调用。"; return 1
      fi
    fi
    backup_install_path "$path" || return 1
    printf '#!/bin/sh\n# install_reality managed logrotate\nexec %s /etc/logrotate-sing-box.conf\n' "$(command -v logrotate)" > "$path" || return 1
    chmod 755 "$path" || return 1
    if _cmd apk; then ensure_crond || return 1; fi
  elif _cmd apk; then
    mkdir -p /etc/periodic/daily || return 1
    if [[ ! -e /etc/periodic/daily/logrotate ]]; then
      backup_install_path /etc/periodic/daily/logrotate || return 1
      printf '#!/bin/sh\n/usr/sbin/logrotate /etc/logrotate.conf\n' > /etc/periodic/daily/logrotate || return 1
      chmod 755 /etc/periodic/daily/logrotate || return 1
    fi
    ensure_crond
  fi
}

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
import base64
import collections
import fcntl
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

CONFIG_DIR = pathlib.Path(sys.argv[1])
CONFIG_FILE = pathlib.Path(sys.argv[2])
REGISTRY = CONFIG_DIR / 'shownode-outbounds.json'
TYPES = {'vless': 'reality', 'hysteria2': 'hy2'}
MANAGED = {'hytvless', 'hythy2'}
SAFE_KEYS = {
    'vless': ('server_port', 'uuid', 'flow', 'packet_encoding', 'network', 'tls', 'transport', 'multiplex'),
    'hysteria2': ('server_port', 'server_ports', 'hop_interval', 'password', 'tls', 'obfs', 'up_mbps', 'down_mbps', 'network'),
}

def warn(message):
    print('shownode: ' + message, file=sys.stderr)

def read_json(path):
    with path.open(encoding='utf-8') as stream:
        return json.load(stream)

def signature(node):
    return hashlib.sha256(json.dumps(node, sort_keys=True, separators=(',', ':')).encode()).hexdigest()

def load_registry():
    try:
        value = read_json(REGISTRY)
    except FileNotFoundError:
        return {}
    if not isinstance(value, dict):
        raise ValueError('invalid node registry')
    return value

def write_entries(entries):
    # Replace atomically, with a private file, and serialize concurrent updates.
    with (CONFIG_DIR / '.shownode.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        data = load_registry()
        data.update(entries)
        fd, tmp = tempfile.mkstemp(prefix='.shownode.', dir=CONFIG_DIR)
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as stream:
                json.dump(data, stream, ensure_ascii=False, indent=2)
                stream.write('\n')
            os.replace(tmp, REGISTRY)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

def read_outbounds(path):
    doc = read_json(path)
    if isinstance(doc, dict):
        doc = doc.get('outbounds', [doc])
    if not isinstance(doc, list) or not all(isinstance(out, dict) for out in doc):
        raise ValueError('expected an outbound object, array, or config with an outbounds array')
    return doc

def no_private_keys(value):
    if isinstance(value, str):
        return not re.search(r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----', value)
    if isinstance(value, list):
        return all(no_private_keys(item) for item in value)
    if isinstance(value, dict):
        return all(key not in ('private_key', 'private_key_path', 'key', 'key_path') and no_private_keys(item)
                   for key, item in value.items())
    return True

def client_outbound(out, name):
    kind = out.get('type')
    if kind not in TYPES or not isinstance(name, str) or not name.strip():
        raise ValueError('unsupported outbound type or empty name')
    server = out.get('server')
    if not isinstance(server, str) or not server or any(ch.isspace() for ch in server):
        raise ValueError('outbound has no usable server address')
    port = out.get('server_port')
    ports = out.get('server_ports')
    valid_port = type(port) is int and 1 <= port <= 65535
    valid_ports = kind == 'hysteria2' and isinstance(ports, list) and bool(ports)
    if valid_ports:
        for value in ports:
            if not isinstance(value, str) or not re.fullmatch(r'[0-9]{1,5}:[0-9]{1,5}', value):
                valid_ports = False
                break
            first, last = map(int, value.split(':'))
            if not 1 <= first <= last <= 65535:
                valid_ports = False
                break
    if (ports is not None and (not valid_ports or port is not None)) or (ports is None and not valid_port):
        raise ValueError('outbound has invalid or ambiguous public ports')
    result = {'type': kind, 'tag': name, 'server': server}
    # Preserve the original field order, but omit profile-only routing settings.
    result.update((key, value) for key, value in out.items() if key in SAFE_KEYS[kind])
    if not no_private_keys(result):
        raise ValueError('outbound contains private key material')
    return result

def entry(node, out, name):
    return {'inbound_sha256': signature(node), 'outbound': client_outbound(out, name)}

def reality_public_key(encoded):
    # A raw X25519 private key wrapped in the standard PKCS#8 DER container.
    try:
        raw = base64.urlsafe_b64decode(encoded + '=' * (-len(encoded) % 4))
        if len(raw) != 32:
            return None
        output = subprocess.run(
            ['openssl', 'pkey', '-inform', 'DER', '-pubout', '-outform', 'DER'],
            input=bytes.fromhex('302e020100300506032b656e04220420') + raw,
            capture_output=True, timeout=3, check=True,
        ).stdout
        prefix = bytes.fromhex('302a300506032b656e032100')
        if not output.startswith(prefix) or len(output) != len(prefix) + 32:
            return None
        return base64.urlsafe_b64encode(output[len(prefix):]).decode().rstrip('=')
    except (OSError, ValueError, subprocess.SubprocessError):
        return None

def legacy_matches(node, out):
    if out.get('type') != node.get('type'):
        return False
    kind = out['type']
    tls, client_tls = node.get('tls') or {}, out.get('tls') or {}
    if kind == 'vless':
        reality, client_reality = tls.get('reality') or {}, client_tls.get('reality') or {}
        public_key = reality_public_key(reality.get('private_key', '')) if reality.get('enabled') else None
        return (public_key is not None and public_key == client_reality.get('public_key')
                and client_reality.get('enabled') is True and tls.get('enabled') is True and client_tls.get('enabled') is True
                and client_reality.get('short_id') in reality.get('short_id', [])
                and tls.get('server_name') == client_tls.get('server_name')
                and not node.get('transport') and not out.get('transport')
                and any(user.get('uuid') == out.get('uuid') and user.get('flow', '') == out.get('flow', '')
                        for user in node.get('users', []) if user.get('uuid')))
    if kind == 'hysteria2':
        cert = tls.get('certificate_path')
        if (not cert or tls.get('enabled') is not True or client_tls.get('enabled') is not True
                or client_tls.get('insecure') or tls.get('server_name') != client_tls.get('server_name')
                or tls.get('alpn', []) != client_tls.get('alpn', [])
                or (node.get('obfs') or {}) != (out.get('obfs') or {})):
            return False
        try:
            with pathlib.Path(cert).open(encoding='ascii') as stream:
                pem = stream.read(65537)
        except (OSError, UnicodeError):
            return False
        return (len(pem) <= 65536 and client_tls.get('certificate') == [pem]
                and any(user.get('password') == out.get('password')
                        for user in node.get('users', []) if user.get('password')))
    return False

def reality_yaml(out):
    tls = out.get('tls') or {}
    reality = tls.get('reality') or {}
    if tls.get('enabled') is not True or reality.get('enabled') is not True:
        return None
    # Only translate the direct TCP profile; keep other imported variants as JSON.
    if (out.get('transport') or (out.get('multiplex') or {}).get('enabled')
            or out.get('network') not in (None, 'tcp')):
        warn('REALITY YAML skipped for unsupported transport settings; use the JSON output')
        return None
    short_id = reality.get('short_id', '')
    if not isinstance(short_id, str):
        warn('REALITY YAML requires a string short-id; use the original client settings')
        return None
    fingerprint = (tls.get('utls') or {}).get('fingerprint') or 'chrome'
    if fingerprint != 'chrome':
        warn('preserving custom REALITY client fingerprint; verify X25519MLKEM768 compatibility in your client')
    lines = [
        f'  - name: {json.dumps(out["tag"], ensure_ascii=False)}',
        '    type: vless',
        f'    server: {json.dumps(out["server"])}',
        f'    port: {out["server_port"]}',
        f'    uuid: {json.dumps(out["uuid"])}',
    ]
    if out.get('flow'):
        lines.append(f'    flow: {json.dumps(out["flow"])}')
    lines.append('    tls: true')
    if tls.get('server_name'):
        lines.append(f'    servername: {json.dumps(tls["server_name"])}')
    if tls.get('alpn'):
        lines.append('    alpn: ' + json.dumps(tls['alpn']))
    lines.extend([
        f'    client-fingerprint: {json.dumps(fingerprint)}',
        '    reality-opts:',
        f'      public-key: {json.dumps(reality["public_key"])}',
        f'      short-id: {json.dumps(short_id)}',
        '      support-x25519mlkem768: true',
        '    network: tcp',
    ])
    return '\n'.join(lines)


def hy2_seconds(value):
    # sing-box durations such as 30s, 5m or 1h become the plain seconds Mihomo expects.
    match = re.fullmatch(r'([0-9]+)([smh])', value or '')
    return int(match.group(1)) * {'s': 1, 'm': 60, 'h': 3600}[match.group(2)] if match else None

def hy2_fingerprint(tls):
    # SHA-256 of the DER certificate, the value Mihomo pins in `fingerprint`.
    pem = (tls.get('certificate') or [''])[0]
    body = ''.join(line.strip() for line in pem.splitlines() if line.strip() and not line.startswith('-----'))
    return hashlib.sha256(base64.b64decode(body)).hexdigest() if body else None

def hy2_yaml(out):
    tls = out.get('tls') or {}
    obfs = out.get('obfs') or {}
    lines = [
        f'  - name: {json.dumps(out["tag"], ensure_ascii=False)}',
        '    type: hysteria2',
        f'    server: {json.dumps(out["server"])}',
    ]
    if 'server_ports' in out:
        ports = ','.join(port.replace(':', '-') for port in out['server_ports'])
        lines.append(f'    ports: {json.dumps(ports)}')
        seconds = hy2_seconds(out.get('hop_interval'))
        if seconds:
            lines.append(f'    hop-interval: {seconds}')
    else:
        lines.append(f'    port: {out["server_port"]}')
    lines.append(f'    password: {json.dumps(out["password"])}')
    if tls.get('server_name'):
        lines.append(f'    sni: {json.dumps(tls["server_name"])}')
    if obfs:
        lines.append(f'    obfs: {obfs["type"]}')
        lines.append(f'    obfs-password: {json.dumps(obfs["password"])}')
    if tls.get('alpn'):
        lines.append('    alpn:')
        lines.extend(f'      - {alpn}' for alpn in tls['alpn'])
    fingerprint = hy2_fingerprint(tls)
    if fingerprint:
        lines.append(f'    fingerprint: {fingerprint}')
    return '\n'.join(lines)

def main(args):
    nodes = [node for node in read_json(CONFIG_FILE).get('inbounds', []) if node.get('type') in TYPES]
    counts = collections.Counter(node.get('tag') for node in nodes)
    tagged = {node['tag']: node for node in nodes if node.get('tag') and counts[node['tag']] == 1}
    if len(args) == 3 and args[0] == '--record-install':
        outs = read_outbounds(pathlib.Path(args[1]))
        entries = {}
        for out in outs:
            tag = {'vless': 'hytvless', 'hysteria2': 'hythy2'}[out['type']]
            name = args[2] if len(outs) == 1 else args[2] + '-' + TYPES[out['type']]
            entries[tag] = entry(tagged[tag], out, name)
        write_entries(entries)
        return
    if len(args) in (3, 4) and args[0] == '--import':
        tag = args[1]
        node = tagged.get(tag)
        if not node:
            raise ValueError('provide an existing, unique server inbound tag')
        matches = [out for out in read_outbounds(pathlib.Path(args[2])) if out.get('type') == node.get('type')
                   and (len(args) == 3 or out.get('tag') == args[3])]
        if len(matches) != 1:
            raise ValueError('provide exactly one compatible outbound or specify its client tag')
        out = matches[0]
        write_entries({tag: entry(node, out, out.get('tag') or tag)})
        warn('bound existing client outbound to ' + tag)
        return
    if args:
        raise ValueError('usage: shownode [--import INBOUND_TAG CLIENT_JSON [OUTBOUND_TAG]]')
    if not nodes:
        warn('no supported VLESS or HY2 inbounds found')
        return
    registry = load_registry()
    legacy_tags = {'reality-in', 'hy2-in'} | MANAGED
    exported = []
    for node in nodes:
        tag = node.get('tag')
        if tag not in tagged:
            warn('missing or duplicate inbound tag; cannot export')
            continue
        record = registry.get(tag)
        if record and record.get('inbound_sha256') == signature(node):
            out = record['outbound']
            exported.append((tag, client_outbound(out, out['tag'])))
            continue
        # Only fall back to a previous installer profile if it uniquely matches
        # this inbound, including its credentials. Never infer Argo endpoints.
        if tag in legacy_tags:
            try:
                outs = read_outbounds(CONFIG_DIR / ('client-' + TYPES[node['type']] + '.json'))
                matches = [out for out in outs if legacy_matches(node, out)
                           and sum(legacy_matches(other, out) for other in nodes) == 1]
                if len(matches) == 1:
                    exported.append((tag, client_outbound(matches[0], tag)))
                    continue
            except (OSError, ValueError, TypeError, AttributeError):
                pass
        warn(f'{tag}: no verified client settings; use shownode --import to bind an existing client JSON file')
    used = set()
    names = collections.Counter(out['tag'] for _, out in exported)
    yaml_nodes = []
    for tag, out in exported:
        name = out['tag']
        if names[name] != 1:
            name = f'{name} ({tag})'
        while name in used:
            name += '_'
        out['tag'] = name
        used.add(name)
        print('\n'.join('    ' + line for line in json.dumps(out, indent=2, ensure_ascii=False).split('\n')) + ',')
        yaml = hy2_yaml(out) if out['type'] == 'hysteria2' else reality_yaml(out)
        if yaml:
            yaml_nodes.append(yaml)
    if yaml_nodes:
        print('\nClash / Mihomo YAML 配置')
        print('\n'.join(yaml_nodes))

if __name__ == '__main__':
    os.umask(0o077)
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stderr.reconfigure(encoding='utf-8', errors='backslashreplace')
    try:
        main(sys.argv[3:])
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        # Avoid dumping input documents or tracebacks containing credentials.
        warn(str(exc) if type(exc) is ValueError else 'could not read or update the node metadata')
        sys.exit(1)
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

# Module: 50_ssh_tools.sh — SSH pubkey/keypair helpers, closepwd, sshkey & shell aliases
# Reads: SSH_DIR, SSH_KEY_REGENERATE, SSH_KEY_DELETE
# Writes: SSH keys/authorized_keys under SSH_DIR, /usr/local/bin/closepwd, /usr/local/bin/sshkey, ~/.bashrc, ~/.profile
# Provides: enable_pubkey_auth, setup_ssh_key, setup_alias

enable_pubkey_auth() {
  local conf=/etc/ssh/sshd_config bk tmp effective
  [[ -s "$SSH_DIR/authorized_keys" ]] || { _warn2 'No authorized_keys; PubkeyAuthentication left unchanged.'; return 0; }
  effective=$(sshd -T -C user=root -f "$conf" 2>/dev/null | awk 'tolower($1)=="pubkeyauthentication" {print tolower($2); exit}') || true
  [[ "$effective" != yes ]] || return 0
  [[ -f "$conf" && ! -L "$conf" ]] || { _warn2 'Missing or symlinked sshd_config; PubkeyAuthentication left unchanged.'; return 1; }
  bk="$conf.bak-$(date +%Y%m%d%H%M%S)"
  cp -p "$conf" "$bk" || return 1
  tmp=$(mktemp /etc/ssh/.pubkey.XXXXXX) || return 1
  { printf '%s\n' 'PubkeyAuthentication yes'; sed -E '/^[[:space:]]*PubkeyAuthentication[[:space:]]/d' "$conf"; } > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$conf"; rm -f "$tmp"
  if ! sshd -t -f "$conf" || [[ $(sshd -T -C user=root -f "$conf" | awk 'tolower($1)=="pubkeyauthentication" {print tolower($2); exit}') != yes ]]; then
    cp -p "$bk" "$conf"; _warn2 'PubkeyAuthentication change failed; sshd_config restored.'; return 1
  fi
  local restarted=0
  if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then
    systemctl restart ssh || systemctl restart sshd || restarted=1
  elif command -v rc-service >/dev/null; then
    rc-service sshd restart 8>&- || rc-service ssh restart 8>&- || restarted=1
  elif command -v service >/dev/null; then
    service ssh restart 8>&- || service sshd restart 8>&- || restarted=1
  else restarted=1; fi
  if [[ "$restarted" != 0 ]]; then
    cp -p "$bk" "$conf" || _warn2 "无法恢复 SSH 配置；备份：$bk"
    _warn2 'SSH 重启失败；已尝试恢复配置，未确认公钥认证生效。保留当前连接并手动检查。'
    return 1
  fi
  _info2 "PubkeyAuthentication enabled; sshd_config backup: $bk"
}

setup_ssh_key() {
  local key="$SSH_DIR/id_ed25519" pub="$SSH_DIR/id_ed25519.pub" auth="$SSH_DIR/authorized_keys" fresh backup derived public_line
  mkdir -p "$SSH_DIR" || return 1
  chmod 700 "$SSH_DIR" || return 1
  if ! _cmd ssh-keygen; then
    _warn2 'ssh-keygen unavailable; preserving all SSH files unchanged.'
    return 0
  fi
  if [[ "${SSH_KEY_REGENERATE:-0}" == 1 ]]; then
    backup=$(mktemp -d "$SSH_DIR/key-backup.XXXXXX") || return 1
    chmod 700 "$backup"
    [[ ! -e "$key" ]] || cp -p "$key" "$backup/id_ed25519" || return 1
    [[ ! -e "$pub" ]] || cp -p "$pub" "$backup/id_ed25519.pub" || return 1
    fresh=$(mktemp -d "$SSH_DIR/new-key.XXXXXX") || return 1
    ssh-keygen -q -t ed25519 -f "$fresh/id_ed25519" -N '' -C "root@$(hostname)" || { rm -rf "$fresh"; return 1; }
    mv -f "$fresh/id_ed25519" "$key" && mv -f "$fresh/id_ed25519.pub" "$pub" || return 1
    rmdir "$fresh"
    _info2 "Old SSH key files backed up in $backup; all authorized_keys entries retained."
  elif [[ -e "$key" && ! -e "$pub" ]]; then
    # Never overwrite/delete a standalone private key, including encrypted keys.
    derived=$(ssh-keygen -y -P '' -f "$key" </dev/null 2>/dev/null) || {
      _warn2 'Cannot derive public key (possibly encrypted); existing private key preserved.'; return 0; }
    printf '%s\n' "$derived" > "$pub" || return 1
  elif [[ ! -e "$key" && ! -e "$pub" ]]; then
    ssh-keygen -q -t ed25519 -f "$key" -N '' -C "root@$(hostname)" || return 1
  fi
  if [[ -s "$pub" ]]; then
    public_line=$(cat "$pub")
    if ! grep -qxF "$public_line" "$auth" 2>/dev/null; then
      # Ensure a previous unterminated line cannot absorb the appended key.
      [[ ! -s "$auth" ]] || printf '\n' >> "$auth"
      printf '%s\n' "$public_line" >> "$auth" || return 1
    fi
    chmod 600 "$pub" "$auth" || return 1
  fi
  if [[ -f "$key" ]]; then
    chmod 600 "$key" || return 1
    if [[ "${SSH_KEY_DELETE:-0}" == 1 ]]; then
      cat "$key" && rm -f "$key" || return 1
      _warn2 'Private key displayed and removed by explicit SSH_KEY_DELETE=1.'
    else _info2 "SSH key preserved: $key. Use sshkey to view; sshkey --delete explicitly removes only that private key."; fi
  fi
}

setup_alias() {
  cat > /usr/local/bin/closepwd <<'CLOSEPWD'
#!/bin/bash
# Explicit opt-in only. Keep the current SSH session open throughout.
set -euo pipefail
[[ $(id -u) == 0 ]] || { echo 'Run closepwd as root.' >&2; exit 1; }
conf=/etc/ssh/sshd_config
[[ -f "$conf" && ! -L "$conf" ]] || { echo 'Missing or symlinked sshd_config; refusing changes.' >&2; exit 1; }
command -v sshd >/dev/null || { echo 'sshd not found.' >&2; exit 1; }
sshd -t -f "$conf" || exit 1
# sshd -T -C evaluates Match for the actual SSH connection. Refuse all
# configured Match blocks (including Includes) rather than claiming that a
# global setting closes password access for every user/address.
debug=$(sshd -T -ddd -f "$conf" 2>&1) || { echo 'Cannot inspect SSH configuration.' >&2; exit 1; }
if grep -Eiq 'checking (syntax for .match|match for)' <<< "$debug"; then
  echo 'SSH configuration contains Match rules; refusing automatic modification. Review all included files manually.' >&2
  exit 1
fi
effective=$(sshd -T -f "$conf") || exit 1
[[ $(awk 'tolower($1)=="pubkeyauthentication" {print tolower($2); exit}' <<< "$effective") == yes ]] || { echo 'Public key authentication is not enabled; refusing.' >&2; exit 1; }
echo 'Only continue after independently verifying a NEW SSH login with your private key.'
echo 'Keep this session open. This changes SSH authentication for the server.'
read -r -p 'Type CLOSE to continue: ' confirm
[[ "$confirm" == CLOSE ]] || { echo 'Cancelled; no changes made.'; exit 1; }
backup=$(mktemp -d /etc/ssh/closepwd-backup.XXXXXX)
chmod 700 "$backup"
cp -p "$conf" "$backup/sshd_config"
tmp=$(mktemp /etc/ssh/.closepwd.XXXXXX)
restart_ssh() {
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    systemctl restart ssh || systemctl restart sshd
  elif command -v rc-service >/dev/null; then
    rc-service sshd restart || rc-service ssh restart
  elif command -v service >/dev/null; then
    service ssh restart || service sshd restart
  else return 1; fi
}
rollback() {
  echo "Failed; restoring SSH configuration from $backup. Keep this session open." >&2
  cp -p "$backup/sshd_config" "$conf" || { echo 'CRITICAL: restore failed; repair SSH manually.' >&2; return 1; }
  sshd -t -f "$conf" && restart_ssh || { echo 'CRITICAL: could not verify or restart restored SSH; repair manually.' >&2; return 1; }
}
# Put global settings first, before any Include or Match. Preserve existing content.
{ printf '%s\n' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no'; cat "$conf"; } > "$tmp"
if ! cat "$tmp" > "$conf"; then rm -f "$tmp"; rollback || true; exit 1; fi
rm -f "$tmp"
if ! sshd -t -f "$conf"; then rollback || true; exit 1; fi
effective=$(sshd -T -f "$conf") || { rollback || true; exit 1; }
if [[ $(awk 'tolower($1)=="passwordauthentication" {print tolower($2); exit}' <<< "$effective") != no || $(awk 'tolower($1)=="kbdinteractiveauthentication" {print tolower($2); exit}' <<< "$effective") != no || $(awk 'tolower($1)=="pubkeyauthentication" {print tolower($2); exit}' <<< "$effective") != yes ]]; then
  echo 'Effective global SSH settings failed verification.' >&2; rollback || true; exit 1
fi
if ! restart_ssh; then rollback || true; exit 1; fi
echo "SSH restarted; backup: $backup/sshd_config"
echo 'Global defaults verified. Match blocks may override them: verify your actual connection with sshd -T -C and test a new login before closing this session.'
CLOSEPWD
  chmod 700 /usr/local/bin/closepwd
  cat > /usr/local/bin/sshkey <<'EOF'
#!/bin/sh
KEY=/root/.ssh/id_ed25519
[ -f "$KEY" ] || { printf '%s\n' 'No retained private key.'; exit 0; }
cat "$KEY" || exit 1
case "${1:-}" in
  --delete) rm -f "$KEY" ;;
  '') printf '%s\n' 'Private key retained. After saving it, sshkey --delete explicitly removes this private key only.' ;;
  *) printf '%s\n' 'Usage: sshkey [--delete]' >&2; exit 1 ;;
esac
EOF
  chmod 755 /usr/local/bin/sshkey
  local rc line
  for rc in "$HOME/.bashrc" "$HOME/.profile"; do
    touch "$rc"
    for line in "alias shownode='/usr/local/bin/shownode'" "alias sshkey='sh /usr/local/bin/sshkey'" "alias showsshkey='sh /usr/local/bin/sshkey'" "alias log='tail -n 100 /var/log/sing-box.log'"; do
      grep -qxF "$line" "$rc" || printf '%s\n' "$line" >> "$rc"
    done
  done
}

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
#!/bin/bash
set -euo pipefail
umask 077
D=/etc/hy2-hop
STATE=$D/state.json
NAT_STATE=$D/nat.json
TABLE=hy2_hopping
err() { printf '[hy2-hop] %s\n' "$*" >&2; return 1; }
iface_valid() { [[ "$1" =~ ^[a-zA-Z0-9_.:-]{1,15}$ && "$1" != lo && "$1" != -* ]]; }
secure() { [[ ! -L "$1" && $(stat -c %u "$1") == 0 && $(stat -c %a "$1") == "$2" ]]; }
put() { local tmp; tmp=$(mktemp "$D/.write.XXXXXX") || return 1; printf '%s\n' "$2" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1"; }
intervals() {
  jq -ce '
    def port: type=="number" and floor==. and .>=1 and .<=65535;
    if type!="array" or length==0 or length>1024 or (all(.[]; type=="array" and length==2 and (.[0]|port) and (.[1]|port) and .[0]<=.[1])|not) then error("invalid intervals") else
    sort_by(.[0],.[1]) | reduce .[] as $x ([]; if length>0 and $x[0]<=.[-1][1]+1 then .[-1][1]=([.[-1][1],$x[1]]|max) else .+[$x] end) |
    if length>64 then error("more than 64 disjoint HY2 intervals") else . end end'
}
hop_load() {
  HOP=$(jq -c '.hop // {mode:"external",ports:[],iface:""}' <<< "$OLD")
  jq -e '.mode=="external" or .mode=="local"' <<< "$HOP" >/dev/null || return 1
  if [[ $(jq -r .mode <<< "$HOP") == local ]]; then
    iface_valid "$(jq -r .iface <<< "$HOP")" || return 1
    [[ $(jq -c .ports <<< "$HOP" | intervals) == "$(jq -c .ports <<< "$HOP")" ]] || return 1
  else jq -e '.mode=="external" and (.ports|type=="array" and length==0) and ((.iface // "")=="")' <<< "$HOP" >/dev/null || { err 'Invalid external hopping state'; return 1; }; fi
}

# Normalize only a redundant UDP equality when the SAME rule already
# contains a UDP destination-port match. All other objects remain significant.
nat_canonical() {
  jq -Sc '
    map(if has("rule") then
      .rule.expr |= (
        if any(.[]; .match.left.payload.protocol?=="udp" and .match.left.payload.field?=="dport") then
          map(select(. != {match:{op:"==",left:{meta:{key:"l4proto"}},right:"udp"}}))
        else . end)
    else . end)'
}
nat_expected() {
  jq -Scn --arg t "$TABLE" --argjson hop "$HOP" --argjson p "$PORT" '
    if $hop.mode!="local" then [] else
    [{table:{family:"inet",name:$t,comment:"hy2-hop v2 owned"}},
     {chain:{family:"inet",table:$t,name:"prerouting",type:"nat",hook:"prerouting",prio:-100,policy:"accept",comment:"hy2-hop v2 owned"}}] +
    [$hop.ports[] | {rule:{family:"inet",table:$t,chain:"prerouting",comment:"hy2-hop v2 owned",expr:[
      {match:{op:"==",left:{meta:{key:"iifname"}},right:$hop.iface}},
      {match:{op:"==",left:{fib:{result:"type",flags:["daddr"]}},right:"local"}},
      {match:{op:"==",left:{meta:{key:"l4proto"}},right:"udp"}},
      {match:{op:"==",left:{payload:{protocol:"udp",field:"dport"}},right:(if .[0]==.[1] then .[0] else {range:.} end)}},
      {redirect:{port:$p}}]}}] end' | nat_canonical
}
nat_snapshot() {
  local rules
  rules=$(nft -j list ruleset) || { err 'Cannot inspect nftables/CAP_NET_ADMIN'; return 1; }
  jq -Sce --arg t "$TABLE" '[.nftables[] | select(to_entries|any(.[]; .value.family=="inet" and (.value.table==$t or (.key=="table" and .value.name==$t)))) | walk(if type=="object" then del(.handle,.index) else . end)]' <<< "$rules" | nat_canonical
}
nat_owned() {
  local actual
  actual=$(nat_snapshot) || return 1
  if [[ -e "$NAT_STATE" || -L "$NAT_STATE" ]]; then
    secure "$NAT_STATE" 600 || return 1
    [[ "$actual" == '[]' || "$actual" == "${NAT_MEMORY:-}" || "$actual" == "$(nat_canonical < "$NAT_STATE")" ]] || { err 'Unknown/modified HY2 nft table: refusing replacement'; return 1; }
    # A missing table may be a reboot; a nonempty table needs the complete saved fingerprint.
  else [[ "$actual" == '[]' ]] || { err 'Foreign same-name nft table; no ownership fingerprint'; return 1; }; fi
}
nat_apply() {
  local actual expected batch
  nat_owned || return 1
  actual=$(nat_snapshot) || return 1
  expected=$(nat_expected) || return 1
  if [[ "$actual" == "$expected" ]]; then
    # A failed atomic apply may leave old rules with the intended new fingerprint file.
    if [[ -e "$NAT_STATE" || "$expected" != '[]' ]]; then put "$NAT_STATE" "$expected" || return 1; fi
    return 0
  fi
  if [[ "$expected" != '[]' ]]; then no_local_nat || return 1; fi
  batch=$(jq -cn --arg t "$TABLE" --argjson a "$actual" --argjson e "$expected" '
    {nftables:((if $a|length>0 then [{delete:{table:{family:"inet",name:$t}}}] else [] end) + ($e|map({add:.})))}') || return 1
  # Check-only and apply are both permission/capability gates; inet NAT needs Linux >=5.2.
  nft -c -j -f /dev/stdin <<< "$batch" || { err 'Local inet redirect unavailable: need nftables, Linux >=5.2 and CAP_NET_ADMIN; no kernel upgrade attempted'; return 1; }
  # Persist INTENDED content first: never claim an arbitrary post-apply snapshot.
  NAT_MEMORY=$actual
  put "$NAT_STATE" "$expected" || return 1
  nft -j -f /dev/stdin <<< "$batch" || return 1
  [[ $(nat_snapshot) == "$expected" ]] || { err 'nft post-apply fingerprint mismatch'; return 1; }
  NAT_MEMORY=$expected
}

choose_iface() {
  local routes names
  if [[ -n "$1" ]]; then IFACE=$1
  else
    routes=$(ip -j -4 route show table all default) || return 1
    names=$(ip -j -6 route show table all default) || return 1
    names=$(jq -rn --argjson a "$routes" --argjson b "$names" '[$a[],$b[]] | if any(.[]; has("nexthops") or (.type // "unicast")!="unicast") then error("multipath/unsupported default route") else map(.dev // error("default route without dev")) | unique | .[] end') || return 1
    [[ -n "$names" && "$names" != *$'\n'* ]] || { err 'Ambiguous/missing default interface; set HY2_HOPPING_INTERFACE explicitly'; return 1; }
    IFACE=$names
    if [[ ${PUBLIC_IFACE_ONLY:-0} == 1 ]]; then
    local addresses
    addresses=$(ip -j address show dev "$IFACE") || return 1
    jq -e 'any(.[].addr_info[]?; .scope=="global" and ((.family=="inet6" and (.local|test("^[23]"))) or (.family=="inet" and (.local|test("^(10\\.|127\\.|169\\.254\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.)")|not))))' <<< "$addresses" >/dev/null || { err 'Automatic interface is private/unclear; explicitly set HY2_HOPPING_INTERFACE'; return 1; }
    fi
  fi
  iface_valid "$IFACE" || { err 'Invalid interface'; return 1; }
  ip -j link show dev "$IFACE" | jq -e 'length==1 and (.[0].flags|index("UP"))!=null' >/dev/null || { err 'Interface missing/down'; return 1; }
}

no_local_nat() {
  local rules
  rules=$(nft -j list ruleset) || return 1
  nat_owned || return 1
  jq -e --arg t "$TABLE" '[.nftables[] | .chain? | select(.type=="nat" and (.family!="inet" or .table!=$t))] | length==0' <<< "$rules" >/dev/null || { err 'Third-party NAT rules present; refusing local forwarding'; return 1; }
}
main() {
  [[ $(id -u) == 0 ]] || return 1
  # HY2_ASSUME_PUBLIC=1: the operator-entered server IP is public, so a private NIC address is expected (1:1 NAT).
  if [[ ${1:-} == probe-interface ]]; then PUBLIC_IFACE_ONLY=1; [[ ${HY2_ASSUME_PUBLIC:-0} == 1 ]] && PUBLIC_IFACE_ONLY=0; choose_iface "${2:-}"; printf '%s\n' "$IFACE"; return; fi
  [[ ! -L "$D" ]] || return 1
  mkdir -p "$D"; chmod 700 "$D"
  secure "$D" 700 || return 1
  [[ ! -L "$D/lock" ]] || return 1
  exec 9>"$D/lock"; flock -x 9
  if [[ ${1:-} == configure ]]; then
    [[ $# == 4 ]] || return 1
    PORT=$2; HOP=$3; CONFIG=$4
    [[ "$PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( PORT<=65535 )) || return 1
    OLD=$(jq -cn --argjson hop "$HOP" '{hop:$hop}')
    hop_load || return 1
    local prior='null' previous_port=$PORT previous_hop=$HOP
    if [[ -e "$STATE" ]]; then secure "$STATE" 600 || return 1; prior=$(jq -ce . "$STATE") || return 1; fi
    if ! nat_apply; then
      HOP=$(jq -c '.hop // {mode:"external",ports:[],iface:""}' <<< "$prior")
      PORT=$(jq -r '.port // 1' <<< "$prior")
      nat_apply || err 'Forwarding recovery failed; inspect the owned nft table before retrying'
      return 1
    fi
    if ! put "$STATE" "$(jq -cn --argjson port "$PORT" --argjson hop "$HOP" --arg config "$CONFIG" '{port:$port,hop:$hop,config:$config}')"; then
      HOP=$(jq -c '.hop // {mode:"external",ports:[],iface:""}' <<< "$prior")
      PORT=$(jq -r '.port // 1' <<< "$prior")
      nat_apply || err 'Forwarding recovery failed; inspect the owned nft table before retrying'
      return 1
    fi
  elif [[ ${1:-} == snapshot ]]; then
    nat_owned && nat_snapshot
  elif [[ ${1:-} == rollback-rules ]]; then
    local actual previous batch
    previous=$(<"$2")
    actual=$(nat_snapshot) || return 1
    [[ "$actual" != "$previous" ]] || return 0
    nat_owned || return 1
    batch=$(jq -cn --arg t "$TABLE" --argjson a "$actual" --argjson p "$previous" '
      {nftables:((if $a|length>0 then [{delete:{table:{family:"inet",name:$t}}}] else [] end) + ($p|map({add:.})))}')
    nft -j -f /dev/stdin <<< "$batch" && [[ $(nat_snapshot) == "$previous" ]]
  elif [[ ${1:-} == restore ]]; then
    [[ -e "$STATE" ]] || return 0
    secure "$STATE" 600 || return 1
    OLD=$(jq -ce . "$STATE"); hop_load || return 1
    PORT=$(jq -er .port <<< "$OLD"); CONFIG=$(jq -er .config <<< "$OLD")
    local configured_ports
    if ! configured_ports=$(jq -c '[.inbounds[]? | select(.type=="hysteria2") | .listen_port]' "$CONFIG"); then
      err "Cannot read HY2 listeners from $CONFIG. Saved forwarding port: $PORT/UDP ($STATE)."
      return 1
    fi
    if ! jq -e --argjson p "$PORT" 'index($p) != null' <<< "$configured_ports" >/dev/null; then
      err "HY2 forwarding port mismatch. Saved: $PORT/UDP ($STATE). Configured HY2 ports: $configured_ports ($CONFIG). See the installer rollback log for the backup paths."
      return 1
    fi
    choose_iface "$(jq -r .iface <<< "$HOP")" || return 1
    nat_apply
  else err 'Usage: hy2-hop restore'; fi
}
main "$@"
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
# vps-network-tools node-switch
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

CONFIG = Path(sys.argv[1])
STATE = Path('/etc/sing-box-node-switch')
TABLE = 'sing_box_node_switch'
CHAIN = 'ingress'
MARK = 'vps-network-tools node-switch v1'
PROTOCOLS = {'vless': ('vless', 'tcp'), 'hy2': ('hysteria2', 'udp')}


def run(args, text=None):
    result = subprocess.run(args, input=text, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, timeout=10, check=False)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f'{args[0]} exited with {result.returncode}')
    return result.stdout


def address(value):
    ip = ipaddress.ip_address(value)
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    if getattr(ip, 'scope_id', None):
        raise ValueError('scoped addresses are unsupported')
    return None if ip.is_unspecified else ip


def overlaps(a, b):
    return a is None or b is None or a == b


def endpoint(name):
    kind, proto = PROTOCOLS[name]
    nodes = json.loads(CONFIG.read_text(encoding='utf-8')).get('inbounds', [])
    matches = [node for node in nodes if node.get('type') == kind]
    if len(matches) != 1:
        raise ValueError(f'need exactly one {kind} inbound (found {len(matches)})')
    node = matches[0]
    port = node.get('listen_port')
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError('inbound does not have a usable listen_port')
    if node.get('detour') or node.get('listen_interface') or (kind == 'vless' and
            (node.get('transport') or {}).get('type') == 'quic'):
        raise ValueError('inbound is not a supported standalone listener')
    ip = address(node.get('listen', '::'))
    if ip is not None and ip.is_loopback:
        raise ValueError('inbound is loopback-only')
    for other in nodes:
        if other is node or other.get('listen_port') != port:
            continue
        other_kind = other.get('type')
        if proto == 'tcp' and other_kind in ('hysteria', 'hysteria2', 'tuic'):
            continue
        if proto == 'udp' and other_kind == 'vless' and (other.get('transport') or {}).get('type') != 'quic':
            continue
        if overlaps(ip, address(other.get('listen', '::'))):
            raise ValueError(f'overlapping sing-box listener on {proto.upper()} {port}')
    return [str(ip) if ip is not None else '', port]


def check_socket(name, target):
    ip, port = target
    ip = address(ip) if ip else None
    proto = PROTOCOLS[name][1]
    # Inspect live sockets too, so an overlapping SSH or other service is not blocked.
    for line in run(['ss', '-H', '-ltnp' if proto == 'tcp' else '-lunp', f'sport = :{port}']).splitlines():
        fields = line.split(None, 5)
        host = fields[3].rsplit(':', 1)[0].strip('[]').split('%', 1)[0]
        bound = None if host == '*' else address(host)
        if overlaps(ip, bound) and not (bound is not None and bound.is_loopback):
            owners = fields[5] if len(fields) == 6 else ''
            if '(("sing-box",' not in owners or '),(' in owners:
                raise ValueError(f'cannot identify overlapping {proto.upper()} {port} socket as sing-box')


def objects(targets):
    if not any(targets.values()):
        return []
    items = [{'table': {'family': 'inet', 'name': TABLE, 'comment': MARK}},
             {'chain': {'family': 'inet', 'table': TABLE, 'name': CHAIN, 'type': 'filter',
                        'hook': 'input', 'prio': -10, 'policy': 'accept'}}]
    for name, target in sorted(targets.items()):
        if target is None:
            continue
        ip, port = target
        proto = PROTOCOLS[name][1]
        expr = [{'match': {'op': '!=', 'left': {'meta': {'key': 'iifname'}}, 'right': 'lo'}}]
        if ip:
            expr.append({'match': {'op': '==', 'left': {'payload': {
                'protocol': 'ip6' if ':' in ip else 'ip', 'field': 'daddr'}}, 'right': ip}})
        expr += [{'match': {'op': '==', 'left': {'payload': {'protocol': proto, 'field': 'dport'}},
                            'right': port}}, {'drop': None}]
        items.append({'rule': {'family': 'inet', 'table': TABLE, 'chain': CHAIN, 'expr': expr}})
    return items


def snapshot():
    items = json.loads(run(['nft', '-j', '-n', 'list', 'ruleset']))['nftables']
    result = []
    for item in items:
        key, obj = next(iter(item.items()))
        if obj.get('family') != 'inet' or (obj.get('name') if key == 'table' else obj.get('table')) != TABLE:
            continue
        obj.pop('handle', None)
        obj.pop('index', None)
        # Some nft versions materialize the protocol guard implicit in a payload selector.
        if key == 'rule':
            expr = obj['expr']
            implicit = {}
            for part in expr:
                payload = part.get('match', {}).get('left', {}).get('payload', {})
                proto = payload.get('protocol')
                if proto in ('tcp', 'udp') and payload.get('field') == 'dport':
                    implicit['l4proto'] = (proto, {'tcp': 6, 'udp': 17}[proto])
                if proto in ('ip', 'ip6') and payload.get('field') == 'daddr':
                    implicit['nfproto'] = ('ipv4', 2) if proto == 'ip' else ('ipv6', 10)
            def redundant(part):
                match = part.get('match', {})
                return match.get('op') == '==' and match.get('right') in implicit.get(
                    match.get('left', {}).get('meta', {}).get('key'), ())
            obj['expr'] = [part for part in expr if not redundant(part)]
        result.append(item)
    return result


def load(path):
    if not path.exists():
        return {}
    data = json.loads(path.read_text(encoding='utf-8'))
    if data['config'] != str(CONFIG):
        raise ValueError('saved switches belong to a different server config')
    targets = data['off']
    for name, target in targets.items():
        if name not in PROTOCOLS or (target is not None and
                (not isinstance(target, list) or len(target) != 2 or not isinstance(target[0], str)
                 or (target[0] and str(address(target[0])) != target[0])
                 or type(target[1]) is not int or not 1 <= target[1] <= 65535)):
            raise ValueError('invalid saved endpoint')
    return targets


def save(path, targets):
    fd, tmp = tempfile.mkstemp(dir=STATE)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump({'config': str(CONFIG), 'off': targets}, stream)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def main(name, action):
    if os.geteuid() != 0:
        raise ValueError('run as root')
    if name not in PROTOCOLS and (name, action) != ('restore', 'restore'):
        raise ValueError('unknown protocol')
    if action not in ('on', 'off', 'status') and (name, action) != ('restore', 'restore'):
        raise ValueError(f'usage: {name} on|off|status')
    STATE.mkdir(mode=0o700, exist_ok=True)
    if STATE.is_symlink() or STATE.stat().st_uid != 0 or STATE.stat().st_mode & 0o077:
        raise ValueError('unsafe switch state directory')
    path = STATE / 'state.json'
    with (STATE / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = load(path)
        if action == 'restore' and not old:
            return 0
        actual = snapshot()
        if actual and actual != objects(old):
            raise ValueError('unexpected nftables switch rules; refusing to overwrite them')
        if action == 'status':
            current = endpoint(name)
            if name in old and (old[name] != current or not actual):
                raise ValueError('saved OFF, but the current listener is not verified as blocked')
            print(f'{name}: ' + ('off (ingress blocked)' if name in old else 'on (no switch block)'))
            return 0
        new = dict(old)
        if action == 'off':
            new[name] = endpoint(name)
            check_socket(name, new[name])
        elif action == 'on':
            if name not in old:
                endpoint(name)
            new.pop(name, None)
        # On normal toggles keep the other protocol's verified live rule intact.
        # Refresh its endpoint only on restore or when the whole table was lost.
        degraded = False
        if action == 'restore' or not actual:
            for other in new:
                if action == 'off' and other == name:
                    continue
                try:
                    new[other] = endpoint(other)
                    check_socket(other, new[other])
                except (ValueError, OSError, RuntimeError, subprocess.SubprocessError, AttributeError, IndexError) as exc:
                    print(f'node-switch: {other} OFF could not be restored: {exc}', file=sys.stderr)
                    new[other] = None
                    degraded = True
        desired = objects(new)
        if actual != desired:
            batch = ([{'delete': {'table': {'family': 'inet', 'name': TABLE}}}] if actual else [])
            batch += [{'add': obj} for obj in desired]
            text = json.dumps({'nftables': batch})
            run(['nft', '-c', '-j', '-f', '-'], text)
            # Write the intended state before applying so a reboot can reapply it.
            save(path, new)
            try:
                run(['nft', '-j', '-f', '-'], text)
            except (OSError, RuntimeError, subprocess.SubprocessError):
                if snapshot() == actual:
                    save(path, old)
                raise
            if snapshot() != desired:
                raise RuntimeError('cannot confirm the resulting nftables rules')
        elif new != old:
            save(path, new)
        if action == 'off':
            print(f'{name}: off (ingress blocked)')
        elif action == 'on':
            print(f'{name}: on (switch block removed)')
        return int(degraded)


if __name__ == '__main__':
    os.umask(0o077)
    try:
        if len(sys.argv) != 4:
            raise ValueError(f'usage: {sys.argv[2]} on|off|status')
        sys.exit(main(*sys.argv[2:]))
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError, KeyError, TypeError,
            AttributeError, IndexError) as exc:
        print(f'node-switch: {exc}', file=sys.stderr)
        sys.exit(1)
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
import copy
import ipaddress
import json
import os
from pathlib import Path
import stat
import sys


def secure(path, directory=False):
    info = path.lstat()
    if (stat.S_ISLNK(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o077 or
            not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode))):
        raise ValueError('unsafe ownership state')


def canonical(items, hy2):
    result = copy.deepcopy(items)
    def clean(value):
        if isinstance(value, dict):
            return {key: clean(part) for key, part in value.items() if key not in ('handle', 'index')}
        if isinstance(value, list):
            return [clean(part) for part in value]
        return value
    for item in result:
        key, obj = next(iter(item.items()))
        if hy2:
            item[key] = obj = clean(obj)
        else:
            obj.pop('handle', None)
            obj.pop('index', None)
        if key != 'rule':
            continue
        implicit = {}
        for part in obj['expr']:
            payload = part.get('match', {}).get('left', {}).get('payload', {})
            proto = payload.get('protocol')
            if proto in ('tcp', 'udp') and payload.get('field') == 'dport':
                implicit['l4proto'] = (proto, {'tcp': 6, 'udp': 17}[proto])
            if not hy2 and proto in ('ip', 'ip6') and payload.get('field') == 'daddr':
                implicit['nfproto'] = ('ipv4', 2) if proto == 'ip' else ('ipv6', 10)
        def redundant(part):
            match = part.get('match', {})
            if hy2:
                return ('l4proto' in implicit and implicit['l4proto'][0] == 'udp' and
                        part == {'match': {'op': '==', 'left': {'meta': {'key': 'l4proto'}}, 'right': 'udp'}})
            return (match.get('op') == '==' and match.get('right') in
                    implicit.get(match.get('left', {}).get('meta', {}).get('key'), ()))
        obj['expr'] = [part for part in obj['expr'] if not redundant(part)]
    return result


try:
    table, filename = sys.argv[1:]
    hy2 = table == 'hy2_hopping'
    actual = []
    for item in json.load(os.fdopen(3))['nftables']:
        key, obj = next(iter(item.items()))
        if obj.get('family') == 'inet' and (obj.get('name') if key == 'table' else obj.get('table')) == table:
            actual.append(item)
    if not actual:
        print('absent')
        sys.exit(0)
    path = Path(filename)
    secure(path.parent, True)
    secure(path)
    saved = json.loads(path.read_text(encoding='utf-8'))
    if hy2:
        expected = saved
        if not isinstance(expected, list) or not expected or expected[0] != {
                'table': {'family': 'inet', 'name': table, 'comment': 'hy2-hop v2 owned'}}:
            raise ValueError('missing HY2 fingerprint')
    else:
        if not isinstance(saved.get('config'), str) or not saved['config'].startswith('/'):
            raise ValueError('invalid switch config path')
        targets = saved['off']
        if not isinstance(targets, dict) or any(key not in ('vless', 'hy2') for key in targets):
            raise ValueError('invalid switch state')
        expected = []
        if any(targets.values()):
            expected = [{'table': {'family': 'inet', 'name': table, 'comment': 'vps-network-tools node-switch v1'}},
                        {'chain': {'family': 'inet', 'table': table, 'name': 'ingress', 'type': 'filter',
                                   'hook': 'input', 'prio': -10, 'policy': 'accept'}}]
        for name, target in sorted(targets.items()):
            if target is None:
                continue
            if (not isinstance(target, list) or len(target) != 2 or not isinstance(target[0], str) or
                    type(target[1]) is not int or not 1 <= target[1] <= 65535):
                raise ValueError('invalid switch endpoint')
            ip, port = target
            if ip and (str(ipaddress.ip_address(ip)) != ip or '%' in ip):
                raise ValueError('invalid switch address')
            expr = [{'match': {'op': '!=', 'left': {'meta': {'key': 'iifname'}}, 'right': 'lo'}}]
            if ip:
                expr.append({'match': {'op': '==', 'left': {'payload': {
                    'protocol': 'ip6' if ':' in ip else 'ip', 'field': 'daddr'}}, 'right': ip}})
            expr += [{'match': {'op': '==', 'left': {'payload': {
                'protocol': 'tcp' if name == 'vless' else 'udp', 'field': 'dport'}}, 'right': port}}, {'drop': None}]
            expected.append({'rule': {'family': 'inet', 'table': table, 'chain': 'ingress', 'expr': expr}})
    if canonical(actual, hy2) != canonical(expected, hy2):
        raise ValueError('foreign/modified same-name table')
    print('owned')
except (OSError, ValueError, KeyError, TypeError, AttributeError, IndexError, StopIteration):
    sys.exit(1)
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
