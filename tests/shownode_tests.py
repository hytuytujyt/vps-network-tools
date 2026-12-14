"""Black-box shownode regression tests; dummy nodes, no network or core needed.

The runtime requires POSIX fcntl locking. Windows must report skips, never a
mocked integration success. Invoke with python3 -I tests/shownode_tests.py.
"""

import copy
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest


HELPER = pathlib.Path(__file__).resolve().parents[1] / 'tools' / 'shownode.py'
YAML_HEADING = 'Clash / Mihomo YAML 配置'
PRIVATE_MARKER = 'SERVER_PRIVATE_KEY_MUST_NOT_BE_EXPORTED'


@unittest.skipIf(os.name == 'nt', 'shownode requires POSIX fcntl; run integration tests on Linux')
class ShownodeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='shownode-tests-')
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.config = self.root / 'config.json'
        self.client = self.root / 'client-input.json'
        # Registration binds these signatures; it must never export server keys.
        self.nodes = [
            {
                'type': 'vless', 'tag': 'hytvless', 'listen_port': 443,
                'users': [{'uuid': '11111111-1111-1111-1111-111111111111'}],
                'tls': {'enabled': True, 'reality': {
                    'enabled': True, 'private_key': PRIVATE_MARKER,
                    'short_id': ['0012'],
                }},
            },
            {
                'type': 'hysteria2', 'tag': 'hythy2', 'listen_port': 8443,
                'tls': {'enabled': True, 'key_path': PRIVATE_MARKER},
            },
        ]
        self.config.write_text(json.dumps({'inbounds': self.nodes}), encoding='utf-8')

    def reality(self):
        return {
            'type': 'vless', 'tag': 'Reality "test"',
            'server': '198.51.100.10', 'server_port': 443,
            'uuid': '11111111-1111-1111-1111-111111111111',
            'flow': 'xtls-rprx-vision',
            'tls': {
                'enabled': True, 'server_name': 'addons.mozilla.org',
                'utls': {'enabled': True, 'fingerprint': 'chrome'},
                'reality': {'enabled': True, 'public_key': 'dummy-public-key', 'short_id': '0012'},
            },
        }

    def hy2(self):
        return {
            'type': 'hysteria2', 'tag': 'HY2 test',
            'server': '198.51.100.20', 'server_ports': ['8443:8443', '30000:30010'],
            'hop_interval': '5m', 'password': 'dummy-password',
            'tls': {'enabled': True, 'server_name': 'hy2.example.com', 'alpn': ['h3']},
            'obfs': {'type': 'salamander', 'password': 'dummy-obfs-password'},
        }

    def run_helper(self, *args, success=True):
        result = subprocess.run(
            [sys.executable, '-I', str(HELPER), str(self.root), str(self.config), *args],
            capture_output=True, encoding='utf-8', timeout=15,
        )
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result

    def register(self, out, method='import', name='Installed node'):
        self.client.write_text(json.dumps([out]), encoding='utf-8')
        if method == 'record':
            self.run_helper('--record-install', str(self.client), name)
            expected = copy.deepcopy(out)
            expected['tag'] = name
            return expected
        tag = 'hytvless' if out['type'] == 'vless' else 'hythy2'
        self.run_helper('--import', tag, str(self.client), out['tag'])
        return copy.deepcopy(out)

    def exported_json(self, text):
        # Runtime emits indented objects with trailing commas, then YAML.
        remaining = text.partition(YAML_HEADING)[0].lstrip()
        decoder = json.JSONDecoder()
        outbounds = []
        while remaining:
            out, end = decoder.raw_decode(remaining)
            outbounds.append(out)
            remaining = remaining[end:].lstrip()
            self.assertTrue(remaining.startswith(','), 'missing outbound separator')
            remaining = remaining[1:].lstrip()
        return outbounds

    def assert_json_unchanged(self, result, expected):
        self.assertEqual(self.exported_json(result.stdout), expected)
        for doc in (self.exported_json(result.stdout), json.loads(
                (self.root / 'shownode-outbounds.json').read_text(encoding='utf-8'))):
            text = json.dumps(doc)
            self.assertNotIn('support-x25519mlkem768', text)
            self.assertNotIn(PRIVATE_MARKER, text)
            self.assertNotIn('private_key', text)
            self.assertNotIn('key_path', text)
        self.assertNotIn(PRIVATE_MARKER, result.stdout + result.stderr)

    def yaml(self, result):
        self.assertIn(YAML_HEADING, result.stdout)
        return result.stdout.partition(YAML_HEADING)[2].strip('\n')

    def assert_scalar(self, yaml, key, value, indent=4):
        prefix = ' ' * indent + key + ': '
        matches = [line[len(prefix):] for line in yaml.splitlines() if line.startswith(prefix)]
        self.assertEqual(len(matches), 1, key)
        scalar = matches[0]
        self.assertEqual(json.loads(scalar) if scalar.startswith('"') else scalar, value)

    def assert_reality_yaml(self, result, out, fingerprint='chrome'):
        name_line = '  - name: ' + json.dumps(out['tag'], ensure_ascii=False)
        blocks = self.yaml(result).split('\n  - name: ')
        yaml = next((block if index == 0 else '  - name: ' + block
                     for index, block in enumerate(blocks)
                     if (block if index == 0 else '  - name: ' + block).startswith(name_line + '\n')), '')
        self.assertTrue(yaml, 'missing named REALITY YAML node')
        self.assertIn(name_line, yaml.splitlines())
        self.assertIn('    type: vless', yaml.splitlines())
        self.assertIn('    tls: true', yaml.splitlines())
        self.assert_scalar(yaml, 'server', out['server'])
        self.assert_scalar(yaml, 'port', str(out['server_port']))
        self.assert_scalar(yaml, 'uuid', out['uuid'])
        self.assert_scalar(yaml, 'servername', out['tls']['server_name'])
        self.assert_scalar(yaml, 'client-fingerprint', fingerprint)
        self.assert_scalar(yaml, 'network', 'tcp')
        reality = out['tls']['reality']
        # Check nesting, JSON-quoted string short-id, and a real unquoted bool.
        block = '\n'.join([
            '    reality-opts:',
            '      public-key: ' + json.dumps(reality['public_key']),
            '      short-id: ' + json.dumps(reality['short_id']),
            '      support-x25519mlkem768: true',
        ])
        self.assertIn(block, yaml)
        self.assertEqual(yaml.count('support-x25519mlkem768:'), 1)
        if 'flow' in out:
            self.assert_scalar(yaml, 'flow', out['flow'])
        else:
            self.assertNotIn('    flow:', yaml)
        return yaml

    def test_record_install_and_import_short_ids(self):
        for method in ('record', 'import'):
            for short_id in ('0012', '1234', '', 'abcdef09'):
                with self.subTest(method=method, short_id=short_id):
                    out = self.reality()
                    out['tls']['reality']['short_id'] = short_id
                    expected = self.register(out, method)
                    result = self.run_helper()
                    self.assert_json_unchanged(result, [expected])
                    self.assert_reality_yaml(result, expected)

    def test_default_fingerprint_when_utls_or_fingerprint_missing(self):
        for utls in (None, {}, {'enabled': True}, {'enabled': True, 'fingerprint': ''}):
            with self.subTest(utls=utls):
                out = self.reality()
                if utls is None:
                    del out['tls']['utls']
                else:
                    out['tls']['utls'] = utls
                expected = self.register(out)
                result = self.run_helper()
                self.assert_json_unchanged(result, [expected])
                self.assert_reality_yaml(result, expected)

    def test_selected_fingerprint_and_flow_preserved(self):
        for fingerprint in ('chrome', 'firefox'):
            for flow in (None, 'xtls-rprx-vision-udp443'):
                with self.subTest(fingerprint=fingerprint, flow=flow):
                    out = self.reality()
                    out['tls']['utls']['fingerprint'] = fingerprint
                    if flow is None:
                        del out['flow']
                    else:
                        out['flow'] = flow
                    out['network'] = 'tcp'
                    expected = self.register(out)
                    result = self.run_helper()
                    self.assert_json_unchanged(result, [expected])
                    self.assert_reality_yaml(result, expected, fingerprint)
                    if fingerprint != 'chrome':
                        self.assertTrue(result.stderr.strip(), 'non-Chrome compatibility warning missing')
                        self.assertIn('custom REALITY client fingerprint', result.stderr)
                        self.assertIn('X25519MLKEM768', result.stderr)

    def test_non_string_short_id_is_json_only_with_warning(self):
        for short_id in (1234, None, ['0012']):
            with self.subTest(short_id=short_id):
                out = self.reality()
                out['tls']['reality']['short_id'] = short_id
                expected = self.register(out)
                result = self.run_helper()
                self.assert_json_unchanged(result, [expected])
                self.assertIn('string short-id', result.stderr)
                self.assertNotIn(YAML_HEADING, result.stdout)
                self.assertNotIn('reality-opts:', result.stdout)

    def test_reality_alpn_is_preserved(self):
        out = self.reality()
        out['tls']['alpn'] = ['h2', 'http/1.1']
        expected = self.register(out)
        result = self.run_helper()
        self.assert_json_unchanged(result, [expected])
        yaml = self.assert_reality_yaml(result, expected)
        self.assertIn('    alpn: ["h2", "http/1.1"]', yaml.splitlines())

    def test_plain_or_disabled_reality_is_json_only(self):
        for mode in ('plain', 'tls-only', 'tls-disabled', 'reality-disabled', 'tls-truthy', 'reality-truthy'):
            with self.subTest(mode=mode):
                out = self.reality()
                if mode == 'plain':
                    del out['tls']
                elif mode == 'tls-only':
                    del out['tls']['reality']
                elif mode == 'tls-disabled':
                    out['tls']['enabled'] = False
                elif mode == 'reality-disabled':
                    out['tls']['reality']['enabled'] = False
                elif mode == 'tls-truthy':
                    out['tls']['enabled'] = 1
                else:
                    out['tls']['reality']['enabled'] = 1
                expected = self.register(out)
                result = self.run_helper()
                self.assert_json_unchanged(result, [expected])
                self.assertNotIn(YAML_HEADING, result.stdout)
                self.assertNotIn('reality-opts:', result.stdout)

    def test_unsupported_transport_or_multiplex_is_json_only_with_warning(self):
        unsupported = [
            {'transport': {'type': 'ws', 'path': '/dummy'}},
            {'transport': {'type': 'grpc', 'service_name': 'dummy'}},
            {'multiplex': {'enabled': True, 'protocol': 'smux'}},
            {'network': 'udp'},
        ]
        for fields in unsupported:
            with self.subTest(fields=fields):
                out = self.reality()
                out.update(fields)
                expected = self.register(out)
                result = self.run_helper()
                self.assert_json_unchanged(result, [expected])
                self.assertTrue(result.stderr.strip(), 'unsupported export must warn')
                self.assertNotIn(YAML_HEADING, result.stdout)
                self.assertNotIn('    network: tcp', result.stdout)
                self.assertNotIn('support-x25519mlkem768:', result.stdout)

    def test_mixed_hy2_and_reality_preserves_hy2_yaml(self):
        hy2 = self.register(self.hy2())
        hy2_only = self.run_helper()
        self.assert_json_unchanged(hy2_only, [hy2])
        hy2_yaml = self.yaml(hy2_only)
        expected_hy2 = '\n'.join([
            '  - name: "HY2 test"',
            '    type: hysteria2',
            '    server: "198.51.100.20"',
            '    ports: "8443-8443,30000-30010"',
            '    hop-interval: 300',
            '    password: "dummy-password"',
            '    sni: "hy2.example.com"',
            '    obfs: salamander',
            '    obfs-password: "dummy-obfs-password"',
            '    alpn:',
            '      - h3',
        ])
        self.assertEqual(hy2_yaml, expected_hy2)
        self.assertNotIn('reality-opts:', hy2_yaml)
        reality = self.register(self.reality())
        mixed = self.run_helper()
        self.assert_json_unchanged(mixed, [reality, hy2])
        self.assert_reality_yaml(mixed, reality)
        self.assertIn(hy2_yaml, self.yaml(mixed))
        self.assertEqual(mixed.stdout.count(YAML_HEADING), 1)

    def test_private_client_material_rejected_before_export(self):
        for extra_tls in (
            {'private_key': PRIVATE_MARKER},
            {'key_path': PRIVATE_MARKER},
            {'certificate': ['-----BEGIN PRIVATE KEY-----\ndummy\n-----END PRIVATE KEY-----']},
        ):
            with self.subTest(extra_tls=extra_tls):
                out = self.reality()
                out['tls'].update(extra_tls)
                self.client.write_text(json.dumps([out]), encoding='utf-8')
                result = self.run_helper('--import', 'hytvless', str(self.client), success=False)
                self.assertIn('private key material', result.stderr)
                self.assertNotIn(PRIVATE_MARKER, result.stdout + result.stderr)
                self.assertFalse((self.root / 'shownode-outbounds.json').exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
