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
