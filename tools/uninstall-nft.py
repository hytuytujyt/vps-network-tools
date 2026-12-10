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
