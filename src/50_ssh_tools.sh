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
# @@EMBED:tools/closepwd.sh@@
CLOSEPWD
  chmod 700 /usr/local/bin/closepwd
  cat > /usr/local/bin/sshkey <<'EOF'
# @@EMBED:tools/sshkey.sh@@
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

