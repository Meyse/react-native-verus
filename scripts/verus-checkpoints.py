#!/usr/bin/env python3
"""Check bundled Verus checkpoints against lightwalletd, and add newer ones.

Needs `grpcurl` (the servers expose gRPC reflection). Run with `python3 -I`.

  python3 -I scripts/verus-checkpoints.py check [--network vrsc|vrsctest] [DIR ...]
      Checks every <height>.json in the given folders (default: the bundled set, that is the Swift
      SDK set in ios/ZCashLightClientKit/Resources/checkpoints/<network> or, before
      `update-sources`, tmp/ZCashLightClientKit/Sources/ZcashLightClientKit/Resources/checkpoints/
      <network>, and checkpoints/<network>).
  python3 -I scripts/verus-checkpoints.py add [--network vrsc|vrsctest] HEIGHT ...
      Fetches, checks and writes checkpoints/<network>/<HEIGHT>.json.
  --server HOST:PORT checks against another light server; `plain:HOST:PORT` turns TLS off (the
      same prefix as the app's QA server override).

The same rules as the app (ios/VerusBirthday.swift, ios/VerusStartRules.swift):
- the file has its network name, its height is the file name, and it has exactly one of the keys
  `tree` and `saplingTree` (the app refuses a file with both);
- the server tree state at that height has the same hash, time and tree; the block at that height
  has that height, hash and time; the tree parses (canonical field elements);
- first-block rule (a start at S): block S carries a Sapling tree size equal to the tree's leaf
  count, and block S + 1 follows block S and carries a tree size whose value minus its Sapling
  outputs equals that leaf count (the count Rust gives the first note it scans).
On VRSC a file that fails the first-block rule fails the check, except the Sapling activation
file: the VRSC set is script-verified, and the app may start a VRSC wallet at a bundled file
without the runtime check when the server cannot be reached. The VRSCTEST set is not
script-verified (the public VRSCTEST server reports no usable tree sizes): the rule is only
reported, and the app starts a VRSCTEST wallet at a bundled file only after the runtime check.
Exit code 1 when any file fails.
"""
import argparse
import base64
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
SERVERS = {
    'vrsc': ('lightwallet.verus.services:8120', 'VRSC'),
    'vrsctest': ('lightwalletd.verustest.net:8125', 'VRSCTEST'),
}
SERVICE = 'cash.z.wallet.sdk.rpc.CompactTxStreamer'
ACTIVATION = {'vrsc': 227520, 'vrsctest': 1}
# Must match VerusStartRules.recentStartsAllowed: only VRSC starts above the Sapling activation.
# Sets whose files must pass the first-block rule here (see the docstring).
SCRIPT_VERIFIED = {'vrsc': True, 'vrsctest': False}
# r, the BLS12-381 scalar field modulus. A Sapling tree node is below it (little-endian).
FIELD_MODULUS = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001


def grpc(server, method, height):
    tls = [] if not server.startswith('plain:') else ['-plaintext']
    address = server[len('plain:'):] if tls else server
    out = subprocess.run(
        ['grpcurl', '-max-time', '30', *tls, '-d', json.dumps({'height': height}), address, f'{SERVICE}/{method}'],
        capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        raise RuntimeError(f'{method}({height}): {out.stderr.strip()}')
    return json.loads(out.stdout)


def tree_size(hex_tree):
    """Leaves in a legacy Sapling commitment tree, or None when it does not parse."""
    try:
        data = bytes.fromhex(hex_tree)
    except ValueError:
        return None
    pos = 0

    def node():
        nonlocal pos
        if pos >= len(data):
            return None
        flag = data[pos]
        pos += 1
        if flag == 0:
            return False
        if flag == 1 and pos + 32 <= len(data):
            if int.from_bytes(data[pos:pos + 32], 'little') >= FIELD_MODULUS:
                return None
            pos += 32
            return True
        return None

    left, right = node(), node()
    if left is None or right is None or (right and not left) or pos >= len(data):
        return None
    count = data[pos]
    pos += 1
    if count > 31:
        return None
    size = int(left) + int(right)
    for level in range(count):
        parent = node()
        if parent is None:
            return None
        if parent:
            size += 1 << (level + 1)
    if pos != len(data) or (size > 0 and not left):
        return None
    return size


def file_tree(local):
    """The tree of a checkpoint file: exactly one of `tree` and `saplingTree`, else None."""
    trees = [local[key] for key in ('tree', 'saplingTree') if key in local]
    return trees[0] if len(trees) == 1 and isinstance(trees[0], str) else None


def block_facts(block):
    meta = block.get('chainMetadata')
    return {
        'height': int(block.get('height', -1)),
        'hash': base64.b64decode(block.get('hash', '')),
        'prev': base64.b64decode(block.get('prevHash', '')),
        'time': int(block.get('time', -1)),
        # None when the block has no chain metadata (Rust then counts outputs only).
        'size': None if meta is None else int(meta.get('saplingCommitmentTreeSize', 0)),
        'outputs': sum(len(tx.get('outputs', [])) for tx in block.get('vtx', [])),
    }


def first_block_problem(height, leaves, at_start, first):
    """The first-block rule (VerusStartRules.firstBlockCheck); None when it passes."""
    if at_start['size'] is None:
        return f'block {height} has no tree size'
    if at_start['size'] != leaves:
        return f"block {height} tree size {at_start['size']} is not the leaf count {leaves}"
    if first['height'] != height + 1:
        return f"next block has height {first['height']}"
    if first['prev'] != at_start['hash']:
        return f'block {height + 1} does not follow block {height}'
    if first['size'] is None:
        return f'block {height + 1} has no tree size'
    count = first['size'] - first['outputs']
    if count != leaves:
        return f'block {height + 1} starts its note count at {count}, not {leaves}'
    return None


def server_checkpoint(server, chain, height):
    """The checked checkpoint at `height` from the server, as written to disk.
    Returns (checkpoint, problems, first-block problem or None)."""
    tree = grpc(server, 'GetTreeState', height)
    at_start = block_facts(grpc(server, 'GetBlock', height))
    first = block_facts(grpc(server, 'GetBlock', height + 1))
    problems = []
    if tree.get('network') != chain:
        problems.append(f"server network {tree.get('network')}")
    if int(tree.get('height', -1)) != height:
        problems.append(f"server tree height {tree.get('height')}")
    if at_start['height'] != height:
        problems.append(f"server block height {at_start['height']}")
    if tree.get('hash') != at_start['hash'][::-1].hex():
        problems.append('tree hash is not the block hash')
    if int(tree.get('time', -1)) != at_start['time']:
        problems.append(f"tree time {tree.get('time')} is not the block time {at_start['time']}")
    leaves = tree_size(tree.get('tree', ''))
    if leaves is None:
        problems.append('server tree does not parse')
        start_problem = 'tree does not parse'
    else:
        start_problem = first_block_problem(height, leaves, at_start, first)
    checkpoint = {'network': chain, 'height': str(height), 'hash': tree.get('hash'),
                  'time': tree.get('time'), 'tree': tree.get('tree')}
    return checkpoint, problems, start_problem


def check_file(server, chain, network, path):
    """Returns (name, problems, start problem or None)."""
    name = os.path.basename(path)
    try:
        with open(path) as f:
            local = json.load(f)
        height = int(name[:-5])
        problems = []
        if local.get('network') != chain:
            problems.append(f"file network {local.get('network')}")
        if str(local.get('height')) != str(height):
            problems.append(f"file height {local.get('height')}")
        local_tree = file_tree(local)
        if local_tree is None:
            problems.append('file needs exactly one of tree and saplingTree')
        elif tree_size(local_tree) is None:
            problems.append('file tree does not parse')
        remote, server_problems, start_problem = server_checkpoint(server, chain, height)
        problems += server_problems
        if local.get('hash') != remote['hash']:
            problems.append('hash differs from server')
        if local.get('time') != remote['time']:
            problems.append(f"time {local.get('time')} differs from server {remote['time']}")
        if local_tree != remote['tree']:
            problems.append('tree differs from server')
        if start_problem and SCRIPT_VERIFIED[network] and height != ACTIVATION[network]:
            problems.append(f'first-block rule: {start_problem}')
        return name, problems, start_problem
    except Exception as error:  # noqa: BLE001 - report every failure, do not stop
        return name, [str(error)], 'not checked'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['check', 'add'])
    parser.add_argument('--network', choices=sorted(SERVERS), default='vrsc')
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('--server', help='HOST:PORT, or plain:HOST:PORT without TLS')
    parser.add_argument('args', nargs='*')
    # Intermixed, so `check --network vrsc DIR` and `--network vrsc check DIR` both work.
    opts = parser.parse_intermixed_args()
    server, chain = SERVERS[opts.network]
    server = opts.server or server

    if opts.command == 'add':
        out_dir = os.path.join(ROOT, 'checkpoints', opts.network)
        os.makedirs(out_dir, exist_ok=True)
        failed = False
        for arg in opts.args:
            height = int(arg)
            checkpoint, problems, start_problem = server_checkpoint(server, chain, height)
            if start_problem and SCRIPT_VERIFIED[opts.network]:
                problems.append(f'first-block rule: {start_problem}')
            if problems:
                print(f'FAIL {height}: {"; ".join(problems)}')
                failed = True
                continue
            path = os.path.join(out_dir, f'{height}.json')
            with open(path, 'w') as f:
                f.write(json.dumps(checkpoint, indent=2) + '\n')
            print(f'added {path}')
        sys.exit(1 if failed else 0)

    sdk_set = os.path.join(ROOT, 'ios/ZCashLightClientKit/Resources/checkpoints', opts.network)
    if not os.path.isdir(sdk_set):
        sdk_set = os.path.join(
            ROOT, 'tmp/ZCashLightClientKit/Sources/ZcashLightClientKit/Resources/checkpoints', opts.network)
    dirs = opts.args or [sdk_set, os.path.join(ROOT, 'checkpoints', opts.network)]
    files = []
    for d in dirs:
        if os.path.isdir(d):
            files += [os.path.join(d, n) for n in os.listdir(d) if n.endswith('.json')]
    files.sort(key=lambda p: int(os.path.basename(p)[:-5]))
    if not files:
        print('no checkpoint files found')
        sys.exit(1)

    # The same height in two folders: the later folder wins (copyCheckpoints overwrites).
    by_name = {}
    for path in files:
        by_name[os.path.basename(path)] = path
    files = sorted(by_name.values(), key=lambda p: int(os.path.basename(p)[:-5]))

    with ThreadPoolExecutor(max_workers=opts.jobs) as pool:
        results = list(pool.map(lambda p: check_file(server, chain, opts.network, p), files))
    failures = [(n, p) for n, p, _ in results if p]
    starts = [n for n, p, start in results if not p and start is None]
    for name, problems in failures:
        print(f'FAIL {name}: {"; ".join(problems)}')
    if not SCRIPT_VERIFIED[opts.network]:
        not_starts = [(n, start) for n, p, start in results if not p and start is not None]
        for name, start in not_starts[:5]:
            print(f'not a start {name}: {start}')
        print(f'{opts.network}: {len(not_starts)} files fail the first-block rule on {server}; the set is not '
              f'script-verified, so the app uses a {opts.network} file only after its runtime check')
    print(f'{opts.network}: {len(files) - len(failures)} of {len(files)} checkpoints pass; '
          f'{len(starts)} pass the first-block rule; '
          f'heights {os.path.basename(files[0])[:-5]} to {os.path.basename(files[-1])[:-5]}')
    sys.exit(1 if failures else 0)


if __name__ == '__main__':
    main()
