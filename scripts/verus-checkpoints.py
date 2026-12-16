#!/usr/bin/env python3
"""Check bundled Verus checkpoints against lightwalletd, and add newer ones.

Needs `grpcurl` (the servers expose gRPC reflection). Run with `python3 -I`.

  python3 -I scripts/verus-checkpoints.py check [--network vrsc|vrsctest] [DIR ...]
      Checks every <height>.json in the given folders (default: the Swift SDK set in
      ios/ZCashLightClientKit/Resources/checkpoints/<network> and checkpoints/<network>).
  python3 -I scripts/verus-checkpoints.py add [--network vrsc|vrsctest] HEIGHT ...
      Fetches, checks and writes checkpoints/<network>/<HEIGHT>.json.

A checkpoint passes when: its network name is the chain's name, its height is the file name,
the server tree state at that height has the same hash and tree, the block at that height has
that hash, the tree parses, and the tree size equals the block's Sapling tree size (when the
block carries it). Exit code 1 when any checkpoint fails.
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


def grpc(server, method, height):
    out = subprocess.run(
        ['grpcurl', '-max-time', '30', '-d', json.dumps({'height': height}), server, f'{SERVICE}/{method}'],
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
    return size if pos == len(data) else None


def server_checkpoint(server, chain, height):
    """The checked checkpoint at `height` from the server, as written to disk."""
    tree = grpc(server, 'GetTreeState', height)
    block = grpc(server, 'GetBlock', height)
    problems = []
    if tree.get('network') != chain:
        problems.append(f"server network {tree.get('network')}")
    if int(tree.get('height', -1)) != height:
        problems.append(f"server tree height {tree.get('height')}")
    block_hash = base64.b64decode(block['hash'])[::-1].hex()
    if tree.get('hash') != block_hash:
        problems.append('tree hash is not the block hash')
    size = tree_size(tree.get('tree', ''))
    if size is None:
        problems.append('server tree does not parse')
    meta_size = int(block.get('chainMetadata', {}).get('saplingCommitmentTreeSize', 0))
    if size is not None and meta_size and size != meta_size:
        problems.append(f'tree size {size} is not the block tree size {meta_size}')
    checkpoint = {'network': chain, 'height': str(height), 'hash': tree.get('hash'),
                  'time': tree.get('time'), 'tree': tree.get('tree')}
    return checkpoint, problems, meta_size


def check_file(server, chain, path):
    name = os.path.basename(path)
    try:
        with open(path) as f:
            local = json.load(f)
        height = int(name[:-5])
        problems = []
        if local.get('network') != chain:
            problems.append(f"file network {local.get('network')}")
        if int(local.get('height', -1)) != height:
            problems.append(f"file height {local.get('height')}")
        local_tree = local.get('tree', local.get('saplingTree'))
        if tree_size(local_tree or '') is None:
            problems.append('file tree does not parse')
        remote, server_problems, meta_size = server_checkpoint(server, chain, height)
        problems += server_problems
        if local.get('hash') != remote['hash']:
            problems.append('hash differs from server')
        if local_tree != remote['tree']:
            problems.append('tree differs from server')
        return name, problems, bool(meta_size)
    except Exception as error:  # noqa: BLE001 - report every failure, do not stop
        return name, [str(error)], False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['check', 'add'])
    parser.add_argument('--network', choices=sorted(SERVERS), default='vrsc')
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('args', nargs='*')
    opts = parser.parse_args()
    server, chain = SERVERS[opts.network]

    if opts.command == 'add':
        out_dir = os.path.join(ROOT, 'checkpoints', opts.network)
        os.makedirs(out_dir, exist_ok=True)
        failed = False
        for arg in opts.args:
            height = int(arg)
            checkpoint, problems, _ = server_checkpoint(server, chain, height)
            if problems:
                print(f'FAIL {height}: {"; ".join(problems)}')
                failed = True
                continue
            path = os.path.join(out_dir, f'{height}.json')
            with open(path, 'w') as f:
                f.write(json.dumps(checkpoint, indent=2) + '\n')
            print(f'added {path}')
        sys.exit(1 if failed else 0)

    dirs = opts.args or [
        os.path.join(ROOT, 'ios/ZCashLightClientKit/Resources/checkpoints', opts.network),
        os.path.join(ROOT, 'checkpoints', opts.network),
    ]
    files = []
    for d in dirs:
        if os.path.isdir(d):
            files += [os.path.join(d, n) for n in os.listdir(d) if n.endswith('.json')]
    files.sort(key=lambda p: int(os.path.basename(p)[:-5]))
    if not files:
        print('no checkpoint files found')
        sys.exit(1)

    with ThreadPoolExecutor(max_workers=opts.jobs) as pool:
        results = list(pool.map(lambda p: check_file(server, chain, p), files))
    failures = [(n, p) for n, p, _ in results if p]
    with_meta = sum(1 for _, p, m in results if m and not p)
    for name, problems in failures:
        print(f'FAIL {name}: {"; ".join(problems)}')
    print(f'{opts.network}: {len(files) - len(failures)} of {len(files)} checkpoints pass '
          f'({with_meta} also matched the block tree size); '
          f'heights {os.path.basename(files[0])[:-5]} to {os.path.basename(files[-1])[:-5]}')
    sys.exit(1 if failures else 0)


if __name__ == '__main__':
    main()
