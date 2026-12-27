#!/usr/bin/env python3
"""Valu: tests of scripts/android-checkpoints.py. Run: python3 tests/scripts/test_android_checkpoints.py

Each test runs the real scripts in a copy of the repository's checkpoint files. A stand-in `grpcurl`
answers from those files, so no test uses the network. SCRIPTS_DIR can point at another version of the
scripts folder.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
SCRIPTS = os.environ.get('SCRIPTS_DIR', os.path.join(REPO, 'scripts'))
ASSETS = os.path.join('android', 'src', 'main', 'assets')
SHIPPED = os.path.join(ASSETS, 'co.electriccoin.zcash', 'checkpoint')
VERIFIED = os.path.join(ASSETS, 'verus')

# Answers GetTreeState and GetBlock for the files in $CHAINS/<network>/<height>.json. The next block
# carries the tree size of the file; a file with "badNextBlock" gets a size that fails the rule.
GRPCURL = '''#!@PYTHON@ -I
import base64, importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location('vc', os.environ['VERUS_CHECKPOINTS'])
vc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vc)
request, server, method = json.loads(sys.argv[-3]), sys.argv[-2], sys.argv[-1].split('/')[-1]
network = {address: name for name, (address, _) in vc.SERVERS.items()}[server]
def load(height):
    path = os.path.join(os.environ['CHAINS'], network, f'{height}.json')
    return json.load(open(path)) if os.path.exists(path) else None
def wire(block_hash):
    return base64.b64encode(bytes.fromhex(block_hash)[::-1]).decode()
height = request['height']
here, before = load(height), load(height - 1)
if method == 'GetTreeState' and here:
    print(json.dumps({key: here[key] for key in ('network', 'height', 'hash', 'time', 'tree')}))
elif method == 'GetBlock' and here:
    print(json.dumps({'height': str(height), 'hash': wire(here['hash']), 'prevHash': '', 'time': here['time'],
                      'chainMetadata': {'saplingCommitmentTreeSize': vc.tree_size(here['tree'])}}))
elif method == 'GetBlock' and before:
    size = vc.tree_size(before['tree']) + (5 if before.get('badNextBlock') else 0)
    print(json.dumps({'height': str(height), 'hash': '', 'prevHash': wire(before['hash']), 'time': 1,
                      'chainMetadata': {'saplingCommitmentTreeSize': size}}))
else:
    sys.exit(f'no answer for {method} {height} on {server}')
'''


class AndroidCheckpoints(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root)
        shutil.copytree(SCRIPTS, os.path.join(self.root, 'scripts'), ignore=shutil.ignore_patterns('__pycache__'))
        shutil.copytree(os.path.join(REPO, 'checkpoints'), os.path.join(self.root, 'checkpoints'))
        for folder in (os.path.join(SHIPPED, 'vrsc'), os.path.join(SHIPPED, 'vrsctest'), VERIFIED):
            shutil.copytree(os.path.join(REPO, folder), os.path.join(self.root, folder))
        # The chains know every shipped checkpoint.
        self.chains = os.path.join(self.root, 'chains')
        for network in ('vrsc', 'vrsctest'):
            shutil.copytree(os.path.join(REPO, SHIPPED, network), os.path.join(self.chains, network))
        self.sdk = os.path.join(self.root, 'sdk')
        os.makedirs(os.path.join(self.root, 'bin'))
        grpcurl = os.path.join(self.root, 'bin', 'grpcurl')
        with open(grpcurl, 'w') as f:
            f.write(GRPCURL.replace('@PYTHON@', sys.executable))
        os.chmod(grpcurl, 0o755)

    def run_script(self, *args):
        env = dict(os.environ, PATH=os.path.join(self.root, 'bin') + os.pathsep + os.environ['PATH'],
                   CHAINS=self.chains, VERUS_CHECKPOINTS=os.path.join(self.root, 'scripts', 'verus-checkpoints.py'))
        result = subprocess.run(
            [sys.executable, '-I', os.path.join(self.root, 'scripts', 'android-checkpoints.py'), *args],
            capture_output=True, text=True, timeout=120, env=env)
        return result.returncode, result.stdout + result.stderr

    def assets(self):
        found = {}
        for folder, _, names in os.walk(os.path.join(self.root, ASSETS)):
            for name in names:
                path = os.path.join(folder, name)
                with open(path, 'rb') as f:
                    found[os.path.relpath(path, self.root)] = f.read()
        return found

    def verified(self, network):
        with open(os.path.join(self.root, VERIFIED, f'{network}-first-block-verified.json')) as f:
            return json.load(f)['heights']

    def add_checkpoint(self, network, height, folders, **extra):
        """Writes a checkpoint at `height` (the tree of a shipped file) into `folders` and the chain."""
        source_dir = os.path.join(self.root, SHIPPED, network)
        with open(os.path.join(source_dir, sorted(os.listdir(source_dir))[0])) as f:
            data = dict(json.load(f), height=str(height))
        for folder, content in [(f, data) for f in folders] + [(os.path.join(self.chains, network), dict(data, **extra))]:
            os.makedirs(folder, exist_ok=True)
            with open(os.path.join(folder, f'{height}.json'), 'w') as f:
                json.dump(content, f)

    def sdk_dir(self, network):
        return os.path.join(self.sdk, 'co.electriccoin.zcash', 'checkpoint', network)

    def test_check_passes_on_the_shipped_files(self):
        code, output = self.run_script('check')
        self.assertEqual(code, 0, output)
        self.assertIn('vrsctest: 2 shipped files', output)

    def test_online_check_asks_the_server_of_each_network(self):
        code, output = self.run_script('check', '--online')
        self.assertEqual(code, 0, output)
        self.assertIn('vrsctest online: 2 of 2', output)

    def test_sync_leaves_the_shipped_files_and_lists_unchanged(self):
        before = self.assets()
        code, output = self.run_script('sync')
        self.assertEqual(code, 0, output)
        self.assertEqual(sorted(before), sorted(self.assets()))
        self.assertEqual(before, self.assets())

    def test_sync_writes_one_list_per_network_with_the_sdk_heights(self):
        self.add_checkpoint('vrsc', 3500000, [self.sdk_dir('vrsc')])
        self.add_checkpoint('vrsctest', 990001, [self.sdk_dir('vrsctest')])
        self.add_checkpoint('vrsctest', 980001, [self.sdk_dir('vrsctest')], badNextBlock=True)
        # The activation file: a wallet that starts there needs no verified height.
        self.add_checkpoint('vrsctest', 1, [self.sdk_dir('vrsctest')])
        code, output = self.run_script('sync', '--sdk-assets', self.sdk)
        self.assertEqual(code, 0, output)
        self.assertEqual(self.verified('vrsctest'), [990001, 1300000, 1370000])
        shipped = sorted(int(n[:-5]) for n in os.listdir(os.path.join(self.root, SHIPPED, 'vrsc')))
        self.assertEqual(self.verified('vrsc'), [3500000] + shipped)
        code, output = self.run_script('check', '--online', '--sdk-assets', self.sdk)
        self.assertEqual(code, 0, output)

    def test_sync_refuses_a_testnet_file_that_fails_the_first_block_rule(self):
        self.add_checkpoint('vrsctest', 1400000, [os.path.join(self.root, 'checkpoints', 'vrsctest')], badNextBlock=True)
        before = self.assets()
        code, output = self.run_script('sync')
        self.assertEqual(code, 1, output)
        self.assertIn('REFUSED vrsctest/1400000.json', output)
        self.assertEqual(before, self.assets())

    def test_sync_drops_a_removed_checkpoint_from_the_list(self):
        os.remove(os.path.join(self.root, 'checkpoints', 'vrsctest', '1370000.json'))
        code, output = self.run_script('sync')
        self.assertEqual(code, 0, output)
        self.assertNotIn(1370000, self.verified('vrsctest'))
        self.assertIn(990001, self.verified('vrsctest'))
        self.assertFalse(os.path.exists(os.path.join(self.root, SHIPPED, 'vrsctest', '1370000.json')))

    def test_check_fails_on_a_changed_testnet_file_and_a_missing_list(self):
        path = os.path.join(self.root, SHIPPED, 'vrsctest', '1370000.json')
        with open(path) as f:
            data = json.load(f)
        with open(path, 'w') as f:
            json.dump(dict(data, network='VRSC'), f)
        os.remove(os.path.join(self.root, VERIFIED, 'vrsctest-first-block-verified.json'))
        code, output = self.run_script('check')
        self.assertEqual(code, 1, output)
        self.assertIn('FAIL vrsctest/1370000.json: network VRSC, expected VRSCTEST; differs from its source', output)
        self.assertIn('FAIL vrsctest: no verified list', output)


if __name__ == '__main__':
    unittest.main()
