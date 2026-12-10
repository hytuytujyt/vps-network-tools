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

