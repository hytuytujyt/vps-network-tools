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
