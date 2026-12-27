#!/usr/bin/env python3
"""Copy the newer Verus checkpoints into the Android library assets, and check them.

One source for both platforms: checkpoints/<network>/<height>.json (checked against lightwalletd
with scripts/verus-checkpoints.py). Android needs them at the asset path the SDK lists,
android/src/main/assets/co.electriccoin.zcash/checkpoint/<network>/, next to the files of the
verus-android-sdk AAR (the asset merge keeps both). Run with `python3 -I`; the online commands
need `grpcurl` on the PATH.

VRSC and VRSCTEST are shipped, by the same rules. Each network has its own server, folder and
verified list.

First-block rule (the Rust scanner takes the first note position of a wallet that starts at
checkpoint S from block S + 1: its Sapling tree size minus its Sapling outputs). A checkpoint S
passes when block S + 1 carries the Sapling tree size and that size minus the block's Sapling
outputs equals the number of leaves of the checkpoint tree. The module may use a checkpoint
without asking the server only when its height is in the verified list of its network
(android/src/main/assets/verus/<network>-first-block-verified.json) that `sync` writes.

  python3 -I scripts/android-checkpoints.py sync [--sdk-assets DIR]
      Checks every checkpoints/<network> file against the lightwalletd of that network
      (scripts/verus-checkpoints.py rules, then the first-block rule) and ships only the files that
      pass; a file that fails is refused (not shipped, exit code 1). Writes the verified list of each
      network: the shipped heights and the SDK's own heights above the Sapling activation that pass.
      Without --sdk-assets the SDK's heights are not checked again: they stay as the list has them.
  python3 -I scripts/android-checkpoints.py check [--sdk-assets DIR] [--online]
      Exit code 1 unless every shipped file equals its source byte for byte, parses in the
      SDK's format (verus-android-sdk 2.1.2 `Checkpoint.from`: keys height, hash, time, tree),
      has the Verus network name and the file name's height, and has a tree that parses; each
      network has a verified list and (with --sdk-assets) every verified height has a file. With
      --sdk-assets (the `assets` folder of the AAR, or sdk-lib/src/main/assets of the SDK source),
      also checks that no shipped file has the name of a file the SDK already has. With --online,
      also checks every shipped file and every verified height (with --sdk-assets) with the
      first-block rule.
"""
import argparse
import filecmp
import importlib.util
import json
import os
import re
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
ANDROID_ASSETS = os.path.join(ROOT, 'android', 'src', 'main', 'assets')
NETWORKS = {'vrsc': 'VRSC', 'vrsctest': 'VRSCTEST'}
SDK_ASSET_DIR = os.path.join('co.electriccoin.zcash', 'checkpoint')
NAME = re.compile(r'^[0-9]+\.json$')


def _verus_checkpoints():
    spec = importlib.util.spec_from_file_location(
        'verus_checkpoints', os.path.join(ROOT, 'scripts', 'verus-checkpoints.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _tree_size():
    return _verus_checkpoints().tree_size


def first_block_problems(vc, server, path):
    """The first-block rule for the checkpoint file at `path` (see the module docstring)."""
    with open(path) as f:
        local = json.load(f)
    height = int(os.path.basename(path)[:-5])
    leaves = vc.tree_size(local.get('tree') or '')
    if leaves is None:
        return ['tree does not parse']
    block = vc.grpc(server, 'GetBlock', height + 1)
    if int(block.get('height', -1)) != height + 1:
        return [f"server gave block {block.get('height')} for {height + 1}"]
    # grpcurl leaves out a zero value: a missing size is "not carried" (never 0 above activation).
    size = int(block.get('chainMetadata', {}).get('saplingCommitmentTreeSize', 0))
    if size == 0:
        return [f'block {height + 1} carries no Sapling tree size']
    outputs = sum(len(tx.get('outputs', [])) for tx in block.get('vtx', []))
    if size - outputs != leaves:
        return [f'block {height + 1}: tree size {size} minus {outputs} outputs is not the {leaves} leaves at {height}']
    return []


def verify_files(network, paths):
    """{path: problems} for the server rules of scripts/verus-checkpoints.py plus the first-block rule."""
    vc = _verus_checkpoints()
    server, chain = vc.SERVERS[network]

    def one(path):
        _, problems, start_problem = vc.check_file(server, chain, network, path)
        # check_file only reports this for a network where iOS makes no recent start; Android does on both.
        if not problems and start_problem and height_of(path) > vc.ACTIVATION[network]:
            problems = [f'first-block rule: {start_problem}']
        if not problems:
            try:
                problems = first_block_problems(vc, server, path)
            except Exception as error:  # noqa: BLE001 - a failure to check is a failure
                problems = [str(error)]
        return path, problems

    with ThreadPoolExecutor(max_workers=8) as pool:
        return dict(pool.map(one, paths))


def height_of(path):
    return int(os.path.basename(path)[:-5])


def sdk_paths(sdk_assets, network):
    sdk_dir = os.path.join(sdk_assets, SDK_ASSET_DIR, network)
    return [os.path.join(sdk_dir, n) for n in json_names(sdk_dir)]


def verified_path(network):
    return os.path.join(ANDROID_ASSETS, 'verus', f'{network}-first-block-verified.json')


def write_verified(network, heights):
    path = verified_path(network)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        f.write(json.dumps(
            {'network': NETWORKS[network], 'rule': 'first-block', 'heights': sorted(heights)}, indent=1) + '\n')
    print(f'{network} verified list: {len(heights)} heights')


def read_verified(network):
    path = verified_path(network)
    if not os.path.exists(path):
        return None
    with open(path) as f:
        data = json.load(f)
    if data.get('network') != NETWORKS[network] or data.get('rule') != 'first-block':
        return None
    return [int(h) for h in data.get('heights', [])]


def source_dir(network):
    return os.path.join(ROOT, 'checkpoints', network)


def android_dir(network):
    return os.path.join(ANDROID_ASSETS, SDK_ASSET_DIR, network)


def json_names(directory):
    if not os.path.isdir(directory):
        return []
    return sorted((n for n in os.listdir(directory) if n.endswith('.json')), key=lambda n: int(n[:-5]))


def sync(sdk_assets):
    activation = _verus_checkpoints().ACTIVATION
    failed = False
    for network in NETWORKS:
        src, dst = source_dir(network), android_dir(network)
        os.makedirs(dst, exist_ok=True)
        results = verify_files(network, [os.path.join(src, n) for n in json_names(src)])
        # Heights of our own files, before and now. The other heights of the list are the SDK's.
        own = {height_of(p) for p in results} | {height_of(n) for n in json_names(dst)}
        names = []
        for path, problems in sorted(results.items(), key=lambda r: height_of(r[0])):
            if problems:
                failed = True
                print(f'REFUSED {network}/{os.path.basename(path)}: {"; ".join(problems)}')
            else:
                names.append(os.path.basename(path))
        for name in os.listdir(dst):
            if name not in names:
                os.remove(os.path.join(dst, name))
                print(f'removed {network}/{name}')
        for name in names:
            target = os.path.join(dst, name)
            if not os.path.exists(target) or not filecmp.cmp(os.path.join(src, name), target, shallow=False):
                shutil.copyfile(os.path.join(src, name), target)
                print(f'copied {network}/{name}')
        print(f'{network}: {len(names)} files shipped, {len(results) - len(names)} refused')
        verified = {height_of(n) for n in names}
        if sdk_assets:
            # The module needs no verified height for a start at the Sapling activation.
            results = verify_files(network, [p for p in sdk_paths(sdk_assets, network) if height_of(p) > activation[network]])
            passed = {height_of(p) for p, problems in results.items() if not problems}
            for path, problems in sorted(results.items(), key=lambda r: height_of(r[0])):
                if problems:
                    print(f'not verified: SDK {network}/{os.path.basename(path)}: {"; ".join(problems)}')
            print(f'SDK {network}: {len(passed)} of {len(results)} pass the first-block rule')
            verified |= passed
        else:
            kept = set(read_verified(network) or []) - own
            print(f'SDK {network}: {len(kept)} verified heights kept, not checked again (no --sdk-assets)')
            verified |= kept
        write_verified(network, verified)
    return 1 if failed else 0


def sdk_format_problems(path, chain, tree_size):
    """Problems of one file in the SDK's format, as `Checkpoint.from` reads it."""
    name = os.path.basename(path)
    if not NAME.match(name):
        # The SDK parses every name in the folder as a number; any other name breaks loadNearest.
        return [f'file name {name} is not <height>.json']
    height = int(name[:-5])
    with open(path, 'rb') as f:
        data = json.loads(f.read().decode('utf-8'))
    problems = []
    if not isinstance(data, dict):
        return ['not a JSON object']
    if data.get('version', 1) != 1:
        problems.append(f"version {data.get('version')}")
    try:
        if int(str(data['height'])) != height:
            problems.append(f"height {data['height']} is not the file name")
    except (KeyError, ValueError):
        problems.append('no numeric height')
    if not (isinstance(data.get('hash'), str) and re.fullmatch(r'[0-9a-f]{64}', data['hash'])):
        problems.append('hash is not 64 hex digits')
    try:
        time = int(str(data['time']))
        if not 0 <= time <= 0xFFFFFFFF:
            problems.append('time outside the UInt range')
    except (KeyError, ValueError):
        problems.append('no numeric time')
    if not isinstance(data.get('tree'), str) or tree_size(data['tree']) is None:
        problems.append('no "tree" key with a tree that parses')
    if data.get('network') != chain:
        problems.append(f"network {data.get('network')}, expected {chain}")
    return problems


def check(sdk_assets, online):
    tree_size = _tree_size()
    failed = False
    for network, chain in NETWORKS.items():
        verified = read_verified(network)
        if verified is None:
            failed = True
            print(f'FAIL {network}: no verified list at {verified_path(network)} (run sync)')
            verified = []
        shipped = {height_of(n) for n in json_names(android_dir(network))}
        if sdk_assets:
            sdk_heights = {height_of(p) for p in sdk_paths(sdk_assets, network)}
            for height in verified:
                if height not in shipped and height not in sdk_heights:
                    failed = True
                    print(f'FAIL {network}: verified height {height} has no file')
        if online:
            paths = [os.path.join(android_dir(network), f'{h}.json') for h in sorted(shipped)]
            if sdk_assets:
                paths += [os.path.join(sdk_assets, SDK_ASSET_DIR, network, f'{h}.json')
                          for h in verified if h not in shipped]
            results = verify_files(network, paths)
            bad = {p: problems for p, problems in results.items() if problems}
            for path, problems in sorted(bad.items()):
                failed = True
                print(f'FAIL first-block {network}/{os.path.basename(path)}: {"; ".join(problems)}')
            print(f'{network} online: {len(results) - len(bad)} of {len(results)} pass the server and first-block rules')
        src, dst = source_dir(network), android_dir(network)
        src_names, dst_names = json_names(src), json_names(dst)
        extra = sorted(set(os.listdir(dst)) - set(src_names)) if os.path.isdir(dst) else []
        missing = sorted(set(src_names) - set(dst_names))
        for name in extra:
            print(f'FAIL {network}/{name}: shipped but not in checkpoints/{network}')
        for name in missing:
            print(f'FAIL {network}/{name}: in checkpoints/{network} but not shipped (run sync)')
        failed |= bool(extra or missing)
        for name in dst_names:
            path = os.path.join(dst, name)
            problems = sdk_format_problems(path, chain, tree_size)
            if name in src_names and not filecmp.cmp(os.path.join(src, name), path, shallow=False):
                problems.append('differs from its source file')
            if problems:
                failed = True
                print(f'FAIL {network}/{name}: {"; ".join(problems)}')
        summary = f'{network}: {len(dst_names)} shipped files'
        if dst_names:
            summary += f', heights {dst_names[0][:-5]} to {dst_names[-1][:-5]}'
        if sdk_assets:
            sdk_dir = os.path.join(sdk_assets, SDK_ASSET_DIR, network)
            sdk_names = json_names(sdk_dir)
            if not sdk_names:
                failed = True
                print(f'FAIL {network}: no SDK checkpoints in {sdk_dir}')
            duplicates = sorted(set(sdk_names) & set(dst_names), key=lambda n: int(n[:-5]))
            for name in duplicates:
                failed = True
                print(f'FAIL {network}/{name}: the SDK already has this file')
            if sdk_names:
                summary += f'; SDK has {len(sdk_names)} files up to {sdk_names[-1][:-5]}, no duplicate' \
                    if not duplicates else f'; {len(duplicates)} duplicates'
        print(summary)
    print('FAIL' if failed else 'OK: every shipped checkpoint parses in the SDK format and equals its source')
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['sync', 'check'])
    parser.add_argument('--sdk-assets')
    parser.add_argument('--online', action='store_true')
    opts = parser.parse_args()
    if opts.command == 'sync':
        return sync(opts.sdk_assets)
    return check(opts.sdk_assets, opts.online)


if __name__ == '__main__':
    sys.exit(main())
