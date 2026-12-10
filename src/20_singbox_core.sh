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

