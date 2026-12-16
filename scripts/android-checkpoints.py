#!/usr/bin/env python3
"""Copy the newer Verus checkpoints into the Android library assets, and check them offline.

One source for both platforms: checkpoints/<network>/<height>.json (checked against lightwalletd
with scripts/verus-checkpoints.py). Android needs them at the asset path the SDK lists,
android/src/main/assets/co.electriccoin.zcash/checkpoint/<network>/, next to the files of the
verus-android-sdk AAR (the asset merge keeps both). Run with `python3 -I`.

  python3 -I scripts/android-checkpoints.py sync
      Makes the Android asset folders equal to checkpoints/vrsc and checkpoints/vrsctest.
  python3 -I scripts/android-checkpoints.py check [--sdk-assets DIR]
      Exit code 1 unless every shipped file equals its source byte for byte, parses in the
      SDK's format (verus-android-sdk 2.1.2 `Checkpoint.from`: keys height, hash, time, tree),
      has the Verus network name and the file name's height, and has a tree that parses.
      With --sdk-assets (the `assets` folder of the AAR, or sdk-lib/src/main/assets of the SDK
      source), also checks that no shipped file has the name of a file the SDK already has.
"""
import argparse
import filecmp
import importlib.util
import json
import os
import re
import shutil
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
NETWORKS = {'vrsc': 'VRSC', 'vrsctest': 'VRSCTEST'}
SDK_ASSET_DIR = os.path.join('co.electriccoin.zcash', 'checkpoint')
ANDROID_ASSETS = os.path.join(ROOT, 'android', 'src', 'main', 'assets')
NAME = re.compile(r'^[0-9]+\.json$')


def _tree_size():
    spec = importlib.util.spec_from_file_location(
        'verus_checkpoints', os.path.join(ROOT, 'scripts', 'verus-checkpoints.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.tree_size


def source_dir(network):
    return os.path.join(ROOT, 'checkpoints', network)


def android_dir(network):
    return os.path.join(ANDROID_ASSETS, SDK_ASSET_DIR, network)


def json_names(directory):
    if not os.path.isdir(directory):
        return []
    return sorted((n for n in os.listdir(directory) if n.endswith('.json')), key=lambda n: int(n[:-5]))


def sync():
    for network in NETWORKS:
        src, dst = source_dir(network), android_dir(network)
        os.makedirs(dst, exist_ok=True)
        names = json_names(src)
        for name in os.listdir(dst):
            if name not in names:
                os.remove(os.path.join(dst, name))
                print(f'removed {network}/{name}')
        for name in names:
            target = os.path.join(dst, name)
            if not os.path.exists(target) or not filecmp.cmp(os.path.join(src, name), target, shallow=False):
                shutil.copyfile(os.path.join(src, name), target)
                print(f'copied {network}/{name}')
        print(f'{network}: {len(names)} files')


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


def check(sdk_assets):
    tree_size = _tree_size()
    failed = False
    for network, chain in NETWORKS.items():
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
    opts = parser.parse_args()
    if opts.command == 'sync':
        sync()
        return 0
    return check(opts.sdk_assets)


if __name__ == '__main__':
    sys.exit(main())
