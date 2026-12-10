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
  REALITY_DEST_CANDIDATES="${REALITY_DEST_CANDIDATES:-addons.mozilla.org:443 www.libreoffice.org:443 www.videolan.org:443 www.debian.org:443 www.postgresql.org:443}"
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

