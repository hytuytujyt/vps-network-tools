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

