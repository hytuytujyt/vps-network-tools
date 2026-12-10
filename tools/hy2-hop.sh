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
